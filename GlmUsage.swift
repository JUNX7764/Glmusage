import Cocoa
import CryptoKit
import Foundation
import CoreFoundation
import SQLite3
import Security
import LocalAuthentication

// MARK: - 凭证读取（复用 ZCode 本地加密凭证库）
//
// ZCode 把订阅 API key 加密存在 ~/.zcode/v2/credentials.json，同一文件并存两代格式：
// - "enc:v1:"：AES-256-GCM，密钥 = SHA256(secret)，secret 取环境变量 ZCODE_CREDENTIAL_SECRET，
//   未设置时用确定性 fallback "zcode-credential-fallback:<platform>:<homedir>:<username>"
//   （与 ZCode 客户端 zcode.cjs 内置逻辑一致）。密文格式 iv.tag.ciphertext，均为 base64url。
// - "enc:v2:os:<sha256(key)前24hex>:<nonce.tag.ciphertext>"（2026-11-11 起 ZCode 自动迁移至此）：
//   AES-256-GCM，密钥（32 字节，base64url 文本）托管在 login keychain，条目 service 为
//   "ZCode Credential Encryption"、account 为 credentials.json 路径的 SHA-256 hex；
//   首次读取由系统弹一次钥匙串授权（点「始终允许」后永久免弹窗）。
//   "enc:v2:env:" 走 ZCode 进程环境派生密钥，本应用无法获取，保持不支持。
// 本应用只读取、绝不写入该文件；key 仅存在于内存，不写日志或诊断状态。

// 进程级钥匙串交互开关锁：SecKeychainGetUserInteractionAllowed / SecKeychainSetUserInteractionAllowed
// 属于进程全局状态，后台 non-interactive 轮询与主线程交互式解锁并发时必须串行保护临界区。
enum GLMKeychainLock {
    private static let lock = NSLock()
    static func withUserInteractionAllowed<T>(interactive: Bool, _ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        var wasAllowed: DarwinBoolean = true
        let restoreInteraction = !interactive && SecKeychainGetUserInteractionAllowed(&wasAllowed) == errSecSuccess
        if restoreInteraction { SecKeychainSetUserInteractionAllowed(false) }
        defer { if restoreInteraction { SecKeychainSetUserInteractionAllowed(wasAllowed.boolValue) } }
        return body()
    }
}

// Only this app's dedicated item is accessed; background reads must never prompt.
enum GLMPlanKeychain {
    static let service = "com.local.glm-usage.coding-plan"
    static let account = "api-key"
    enum ReadResult { case key(String), missing, unavailable }
    static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
    static func read(account: String = "api-key", interactive: Bool = false) -> ReadResult {
        var q = query()
        q[kSecAttrAccount as String] = account
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        if !interactive {
            let context = LAContext(); context.interactionNotAllowed = true
            q[kSecUseAuthenticationContext as String] = context
        }
        return GLMKeychainLock.withUserInteractionAllowed(interactive: interactive) {
            var result: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &result)
            if status == errSecItemNotFound { return .missing }
            guard status == errSecSuccess, let data = result as? Data,
                  let value = String(data: data, encoding: .utf8), !value.isEmpty else { return .unavailable }
            return .key(value)
        }
    }
    // Called only after the user submits a verified key. Existing items are updated in place;
    // an access denial never deletes the old item.
    static func save(_ key: String, account: String = "api-key") -> Bool {
        GLMKeychainLock.withUserInteractionAllowed(interactive: true) {
            let q = query()
            var item = q
            item[kSecAttrAccount as String] = account
            item[kSecValueData as String] = Data(key.utf8)
            let status = SecItemUpdate(item as CFDictionary, [kSecValueData as String: Data(key.utf8)] as CFDictionary)
            if status == errSecSuccess { return true }
            guard status == errSecItemNotFound else { return false }
            return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        }
    }

    // 仅「断开连接」入口调用：用户显式放弃已保存的连接，回退凭据库自动读取。
    static func delete() {
        GLMKeychainLock.withUserInteractionAllowed(interactive: true) {
            _ = SecItemDelete(query() as CFDictionary)
        }
    }
}

// ZCode 新版凭据（enc:v2:os:）的加密密钥托管在 login keychain。授权一次后进程可静默
// 读取；读取结果仅进程内缓存，绝不落盘。后台路径一律 non-interactive（与 GLMPlanKeychain
// 同一红线：background reads must never prompt），交互式读取只在用户显式解锁时发生。
enum ZCodeSystemKey {
    static let service = "ZCode Credential Encryption"
    /// 解密密钥的自有镜像条目（本应用钥匙串）。ZCode 每次重写凭据会重置其条目 ACL，
    /// 且重构建部署会令既有授权失效（2026-11-24 实测：每换一个二进制就回到「待授权」）；
    /// 自有条目由本应用创建、跨重构建可读（API Key 同机制），交互授权成功一次即写入，
    /// 此后所有重启/升级免弹窗。密钥仅存登录钥匙串，与凭据文件同一保护域，不落日志/status.json。
    static let mirrorAccount = "zcode-system-key"
    private static let lock = NSLock()
    private static var cached: Data?

    static func accountHex(forPath path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static var isUnlocked: Bool {
        lock.lock(); defer { lock.unlock() }
        return cached != nil
    }

    static func cache(_ key: Data) {
        lock.lock(); cached = key; lock.unlock()
    }

    /// 单次 keychain 查询。interactive=true 时允许系统弹授权框（仅用户显式解锁路径）。
    /// 注意：GLMKeychainLock 不可重入，镜像写入必须在锁外执行（save 内部会再拿锁，
    /// 持锁嵌套 = 主线程死锁——2026-12-04 实测授权成功即卡死）。
    static func valueData(interactive: Bool) -> Data? {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: accountHex(forPath: CredStore.credPath),
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        if !interactive {
            let context = LAContext(); context.interactionNotAllowed = true
            q[kSecUseAuthenticationContext as String] = context
        }
        let text: String? = GLMKeychainLock.withUserInteractionAllowed(interactive: interactive) {
            var result: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
                  let raw = result as? Data else { return nil }
            return String(data: raw, encoding: .utf8)
        }
        guard let text, !text.isEmpty else { return nil }
        // 成功读取即镜像到自有条目（幂等更新，锁外），下次非交互读失败时由 shared() 回退使用
        GLMPlanKeychain.save(text, account: mirrorAccount)
        return CredStore.base64urlDecode(text)
    }

    /// 后台读取：优先进程内缓存，miss 时 non-interactive 查询（成功才缓存；失败不缓存，
    /// 下一轮刷新会重试，用户授权后自动恢复）。
    static func shared() -> Data? {
        lock.lock(); let hit = cached; lock.unlock()
        if let hit { return hit }
        if let fresh = valueData(interactive: false) {
            cache(fresh)
            return fresh
        }
        // ZCode 条目非交互读被拒（ACL 被重写/二进制换签）：回退自有镜像条目
        if case .key(let text) = GLMPlanKeychain.read(account: mirrorAccount),
           let decoded = CredStore.base64urlDecode(text), !decoded.isEmpty {
            cache(decoded)
            return decoded
        }
        return nil
    }
}

enum CredStore {
    static let credPath = NSHomeDirectory() + "/.zcode/v2/credentials.json"
    // 允许用环境变量直接提供 key（调试 / 无 ZCode 凭证库的场景）
    static let envKey = "GLM_API_KEY"
    static let newCredentialMessage = "ZCode 新版登录暂不支持"
    // enc:v2:os: 凭据存在但系统密钥未授权（用户拒绝/未弹框）——可恢复，引导解锁。
    static let v2LockedMessage = "ZCode 凭据待授权，请点击「修复连接」"
    static let missingPlanMessage = "未找到或无法读取 ZCode 凭证"

    // v2 凭据解密失败的错误分类（仅读进程内缓存，不触 keychain，self-test 可覆盖）：
    // 注入过密钥或已解锁仍解不开 → ZCode 又改格式（不可恢复）；否则视为密钥待授权（可恢复）。
    static func v2FailureMessage(systemKey: Data?) -> String {
        systemKey != nil || ZCodeSystemKey.isUnlocked ? newCredentialMessage : v2LockedMessage
    }

    static let keychainUnavailableMessage = "已保存的套餐连接暂不可用，请重新连接"
    // A single non-interactive lookup per process avoids repeated Keychain prompts/work.
    // 独立锁保护进程内缓存读写，持锁期间绝不执行 Keychain 交互或删除调用。
    private static let savedKeyLock = NSLock()
    private static var _savedKey: GLMPlanKeychain.ReadResult?

    private static func readSavedKey() -> GLMPlanKeychain.ReadResult {
        savedKeyLock.lock()
        if let cached = _savedKey {
            savedKeyLock.unlock()
            return cached
        }
        savedKeyLock.unlock()
        let fresh = GLMPlanKeychain.read(interactive: false)
        savedKeyLock.lock()
        if let existing = _savedKey {
            savedKeyLock.unlock()
            return existing
        }
        _savedKey = fresh
        savedKeyLock.unlock()
        return fresh
    }

    static func useSavedKey(_ key: String) {
        savedKeyLock.lock()
        _savedKey = .key(key)
        savedKeyLock.unlock()
    }
    // 仅离线自测清理进程内缓存（绝不触发 Keychain 删除）
    static func resetSavedKeyCacheForTesting() {
        savedKeyLock.lock()
        _savedKey = nil
        savedKeyLock.unlock()
    }
    // 断开已保存连接：删除钥匙串条目并回到凭据库自动读取路径（用户显式操作）。
    static func forgetSavedKey() {
        GLMPlanKeychain.delete()
        savedKeyLock.lock()
        _savedKey = .missing
        savedKeyLock.unlock()
    }
    static func unlockSavedKey() -> Bool {
        let result = GLMPlanKeychain.read(interactive: true)
        if case .key = result {
            savedKeyLock.lock()
            _savedKey = result
            savedKeyLock.unlock()
            return true
        }
        return false
    }
    static var isSavedKeyActive: Bool {
        let env = ProcessInfo.processInfo.environment[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if env?.isEmpty == false { return false }
        if case .key = readSavedKey() { return true }
        return false
    }
    // 条目存在但当前二进制不在 ACL（更新后签名指纹变化）→ 交互式解锁可恢复
    static var savedKeyNeedsUnlock: Bool {
        if case .unavailable = readSavedKey() { return true }
        return false
    }
    static func loadApiKey() -> String? {
        loadPlanCredential().key
    }

    struct TypedPlanCredential {
        let key: String?
        let error: String
        let mode: GLMQuotaHistoryContext.Mode?
        // OAuth 回退模式下可证明的同源账号 id（直连取 user_info.id，关联取 linked_bigmodel.customerId）；nil = 退回会话历史
        var oauthHistoryIdentity: String? = nil
        // 区分直连 BigModel OAuth 与 ZCode 4.0 oauth:linked_bigmodel，保证两者历史分区域隔离
        var isLinkedOAuth: Bool = false
        var context: GLMQuotaHistoryContext? {
            guard let key, let mode else { return nil }
            if mode == .apiKey { return .apiKey(key) }
            guard let id = oauthHistoryIdentity else { return .oauth }
            return isLinkedOAuth ? .oauthLinked(customerId: id) : .oauth(userInfoId: id)
        }
    }
    static func loadPlanCredential() -> (key: String?, error: String) {
        let result = loadPlanCredentialTyped()
        return (result.key, result.error)
    }
    static func loadPlanCredentialTyped() -> TypedPlanCredential {
        let envValue = ProcessInfo.processInfo.environment[envKey]
        if let value = envValue, !value.trimmingCharacters(in: .whitespaces).isEmpty {
            return .init(key: value, error: "", mode: .apiKey)
        }
        switch readSavedKey() {
        case .key(let key): return .init(key: key, error: "", mode: .apiKey)
        case .unavailable: return .init(key: nil, error: keychainUnavailableMessage, mode: nil)
        case .missing: return resolvePlanCredentialTyped(record: credentialRecord() ?? [:])
        }
    }
    static func resolvePlanCredentialTyped(envValue: String? = nil, record: [String: String], secret: String? = nil, systemKey: Data? = nil) -> TypedPlanCredential {
        if let value = envValue, !value.trimmingCharacters(in: .whitespaces).isEmpty {
            return .init(key: value, error: "", mode: .apiKey)
        }
        // 优先级：preferredApiKey > oauth:bigmodel:access_token > oauth:linked_bigmodel。
        // 严禁静默降级：高优先级候选存在（非空）且加密不可用/解密失败时必须直接报错，
        // 绝不跳过它去读取低优先级或关联账号的凭据。
        if let apiCandidate = preferredApiKey(record: record) {
            if apiCandidate.hasPrefix("enc:v2:env:") { return .init(key: nil, error: newCredentialMessage, mode: nil) }
            if let key = decrypt(apiCandidate, secret: secret, systemKey: systemKey), !key.isEmpty {
                return .init(key: key, error: "", mode: .apiKey)
            }
            if apiCandidate.hasPrefix("enc:v2:") {
                return .init(key: nil, error: v2FailureMessage(systemKey: systemKey), mode: nil)
            }
            return .init(key: nil, error: missingPlanMessage, mode: nil)
        }
        if let directOAuth = record["oauth:bigmodel:access_token"], !directOAuth.isEmpty {
            if directOAuth.hasPrefix("enc:v2:env:") { return .init(key: nil, error: newCredentialMessage, mode: nil) }
            if let key = decrypt(directOAuth, secret: secret, systemKey: systemKey), !key.isEmpty {
                let identity = directOAuthHistoryIdentity(record: record, secret: secret, systemKey: systemKey)
                return .init(key: key, error: "", mode: .oauth, oauthHistoryIdentity: identity)
            }
            if directOAuth.hasPrefix("enc:v2:") {
                return .init(key: nil, error: v2FailureMessage(systemKey: systemKey), mode: nil)
            }
            return .init(key: nil, error: missingPlanMessage, mode: nil)
        }
        if let linkedOAuth = record[GLMLinkedBigModel.credentialKey], !linkedOAuth.isEmpty {
            if linkedOAuth.hasPrefix("enc:v2:env:") { return .init(key: nil, error: newCredentialMessage, mode: nil) }
            guard let plain = decrypt(linkedOAuth, secret: secret, systemKey: systemKey) else {
                if linkedOAuth.hasPrefix("enc:v2:") {
                    return .init(key: nil, error: v2FailureMessage(systemKey: systemKey), mode: nil)
                }
                return .init(key: nil, error: missingPlanMessage, mode: nil)
            }
            guard let payload = GLMLinkedBigModel.parse(plain) else {
                return .init(key: nil, error: missingPlanMessage, mode: nil)
            }
            return .init(key: payload.accessToken, error: "", mode: .oauth,
                         oauthHistoryIdentity: payload.customerId, isLinkedOAuth: true)
        }
        return .init(key: nil, error: missingPlanMessage, mode: nil)
    }

    private static func credentialRecord() -> [String: String]? {
        guard let data = FileManager.default.contents(atPath: credPath) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: String]
    }

    static func resolvePlanCredential(envValue: String? = nil, record: [String: String], secret: String? = nil, systemKey: Data? = nil) -> (key: String?, error: String) {
        let result = resolvePlanCredentialTyped(envValue: envValue, record: record, secret: secret, systemKey: systemKey)
        return (result.key, result.error)
    }

    static func preferredApiKey(record obj: [String: String]) -> String? {
        // 包含新版候选，避免跳过优先账户后静默使用其他账户。
        var candidates: [(key: String, enc: String)] = []
        for (k, v) in obj {
            guard (v.hasPrefix("enc:v1:") || v.hasPrefix("enc:v2:")), k.contains("api-key"), k.contains("coding-plan") else {
                continue
            }
            candidates.append((k, v))
        }
        candidates.sort { a, b in
            let am = a.key.contains("bigmodel"), bm = b.key.contains("bigmodel")
            if am != bm { return am }            // bigmodel 优先
            return a.key < b.key
        }
        return candidates.first?.enc
    }

    // 重置卡（额度重置卡）接口所需的两个 ZCode 登录态 token（同一密文格式、同一把密钥）。
    static func loadResetCredential() -> (tokens: (jwt: String, maas: String)?, error: String) {
        resolveResetCredential(record: credentialRecord() ?? [:])
    }

    static func resolveResetCredential(record: [String: String], secret: String? = nil, systemKey: Data? = nil) -> (tokens: (jwt: String, maas: String)?, error: String) {
        let jwtValue = record["zcodejwttoken"] ?? ""
        let directMaasValue = record["oauth:bigmodel:access_token"] ?? ""
        // 仅当 oauth:bigmodel:access_token 缺失/为空时才回退 oauth:linked_bigmodel，禁止静默降级。
        let useLinkedMaas = directMaasValue.isEmpty
        let maasSourceValue = useLinkedMaas ? (record[GLMLinkedBigModel.credentialKey] ?? "") : directMaasValue
        if jwtValue.hasPrefix("enc:v2:env:") || maasSourceValue.hasPrefix("enc:v2:env:") { return (nil, newCredentialMessage) }
        let jwtDecrypted = decrypt(jwtValue, secret: secret, systemKey: systemKey)
        let maasDecrypted = decrypt(maasSourceValue, secret: secret, systemKey: systemKey)
        let jwt = jwtDecrypted?.trimmingCharacters(in: .whitespacesAndNewlines)
        let maas: String?
        if useLinkedMaas {
            maas = maasDecrypted.flatMap { GLMLinkedBigModel.parse($0)?.accessToken }
        } else {
            maas = maasDecrypted?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let jwt, !jwt.isEmpty, let maas, !maas.isEmpty else {
            let jwtV2Failed = jwtDecrypted == nil && jwtValue.hasPrefix("enc:v2:")
            let maasV2Failed = maasDecrypted == nil && maasSourceValue.hasPrefix("enc:v2:")
            if jwtV2Failed || maasV2Failed {
                return (nil, v2FailureMessage(systemKey: systemKey))
            }
            return (nil, "未找到或无法读取 ZCode 登录凭证")
        }
        return ((jwt, maas), "")
    }

    /// 邮箱展示决策（纯函数，self-test 直接覆盖整条 loadAccountEmail 集成路径；
    /// 不触碰真实凭据）。返回 nil = 整行隐藏：
    /// - env 提供过 GLM_API_KEY（非空白）→ 凭据源被覆盖，user_info 与实际 key 无法证明同账号；
    /// - 任何 api-key 候选（含 zai 系、单个或多个）→ 候选归属与 user_info（最后一次 OAuth
    ///   登录写入）无法证明同一账号，唯一候选同样不能证明；
    /// - 仅纯 bigmodel OAuth 回退且 access_token 非空时，user_info 才与该 token 同源；
    /// - 只信 rawProfile.email（username 是 name→email→user_id 回退链，不可靠；顶层 email 无证据）。
    static func resolveAccountEmail(envValue: String?, credentialKeyCandidates: Int,
                                    oauthAccessToken: String?, userInfoJSON: String?) -> String? {
        let trimmedEnv = envValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedEnv == nil || trimmedEnv?.isEmpty == true else { return nil }   // env 覆盖 → 隐藏
        guard credentialKeyCandidates == 0 else { return nil }
        guard let token = oauthAccessToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return nil }
        guard let jsonString = userInfoJSON, !jsonString.isEmpty,
              let info = (try? JSONSerialization.jsonObject(with: Data(jsonString.utf8))) as? [String: Any],
              let profile = info["rawProfile"] as? [String: Any],
              let email = profile["email"] as? String else { return nil }
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return isValidEmail(trimmed) ? trimmed : nil
    }

    // 头部可选邮箱：仅从现有凭据库的 oauth:bigmodel:user_info（同一加密格式）读取；
    // 不新增任何网络请求。任一环节失败 → nil（界面整行隐藏，不占空行、不填演示邮箱）。
    // 邮箱不是密钥，但仍只在内存使用：不写 status.json、不打日志。
    static func loadAccountEmail() -> String? {
        let envValue = ProcessInfo.processInfo.environment[envKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if envValue?.isEmpty == false { return nil }   // env 覆盖凭据源 → 隐藏
        guard let obj = credentialRecord(), preferredApiKey(record: obj) == nil else { return nil }
        return zcodeAccountEmail(record: obj)
    }

    // MARK: 监控接口 host 选择（zai_cn OAuth 迁移配套）
    //
    // ZCode 2026-11-24 迁移 zai_cn OAuth 后，新 token 对 open.bigmodel.cn 全线 401（实测）。
    // 官方 glm-plan-usage 插件口径（zai-org/zai-coding-plugins query-usage.mjs）：
    // 两平台 monitor 路径完全相同、仅 host 不同（open.bigmodel.cn ↔ api.z.ai），
    // 且 ZAI 平台 Authorization 用裸 token（无 Bearer 前缀）。
    static let bigmodelMonitorHost = "https://open.bigmodel.cn"
    /// zai_cn 键族走 ZCode 自有域：官方插件按 ANTHROPIC_BASE_URL 的 host 推 monitor 路径，
    /// ZCode 桌面端的会话 base 是 zcode.z.ai/api/v1/zcode-plan/anthropic → monitor 同 host；
    /// api.z.ai 实测对该 OAuth token 仍 401（2026-11-24），zcode.z.ai 已验证接受同族 token（重置卡）
    static let zaiMonitorHost = "https://zcode.z.ai"

    /// 纯函数（self-test 直测）：按凭据键族判监控 host。linked_bigmodel（中国版挂靠凭证）
    /// 与旧 bigmodel 键都属 bigmodel 平台；仅剩 zai_cn 键才是 z.ai 平台。
    static func monitorHost(record: [String: String]) -> String {
        let hasZai = record["oauth:zai_cn:access_token"] != nil || record["oauth:zai:access_token"] != nil
        let hasBigmodel = record["oauth:bigmodel:access_token"] != nil || record["oauth:linked_bigmodel"] != nil
        return hasBigmodel || !hasZai ? bigmodelMonitorHost : zaiMonitorHost
    }

    /// 生产用：读真实凭据库判 host（本地文件读取，无钥匙串、无网络）
    static func monitorHost() -> String {
        monitorHost(record: credentialRecord() ?? [:])
    }

    /// 解密 ZCode OAuth 记录的 access_token 与 user_info（同一 enc 格式）。
    /// user_info 无 enc 前缀时按明文处理；字段缺失返回 nil，不做任何同源判断。
    static func decryptZCodeOAuthRecord(_ record: [String: String], secret: String? = nil, systemKey: Data? = nil) -> (token: String?, userInfoJSON: String?) {
        let token = decrypt(record["oauth:bigmodel:access_token"] ?? "", secret: secret, systemKey: systemKey)
        let rawUserInfo = record["oauth:bigmodel:user_info"] ?? ""
        let userInfoJSON = rawUserInfo.isEmpty ? nil : (rawUserInfo.hasPrefix("enc:") ? decrypt(rawUserInfo, secret: secret, systemKey: systemKey) : rawUserInfo)
        return (token, userInfoJSON)
    }

    // 手动连接的 Key 可能属于另一个账号：仅把邮箱作为 ZCode 登录身份展示，不能归属给套餐。
    // 不请求网络、不交互式访问钥匙串；读取失败即隐藏，不复用旧邮箱。
    static func zcodeAccountEmail(record: [String: String], secret: String? = nil, systemKey: Data? = nil) -> String? {
        let parts = decryptZCodeOAuthRecord(record, secret: secret, systemKey: systemKey)
        return resolveAccountEmail(envValue: nil, credentialKeyCandidates: 0,
                                   oauthAccessToken: parts.token, userInfoJSON: parts.userInfoJSON)
    }
    static func loadZCodeAccountEmail() -> String? {
        guard let record = credentialRecord() else { return nil }
        return zcodeAccountEmail(record: record)
    }

    /// OAuth 回退历史的同源身份证明：与邮箱展示同一套守卫哲学——
    /// 存在任何 api-key 候选（key 无法证明与 user_info/linked_bigmodel 同账号）、token 缺失/解密失败、
    /// 或缺少可证服务端账号 id 时一律 nil（历史退回会话模式，不落盘）。
    /// - 直接 `oauth:bigmodel:access_token`：取 `oauth:bigmodel:user_info` 顶层 `id`；
    /// - 仅当 `oauth:bigmodel:access_token` 缺失/为空时，才回退取 `oauth:linked_bigmodel` 内的 `customerId`。
    /// 返回值仅用于分区哈希：不写 status.json、不打日志、不进 JSON 内容。
    static func oauthHistoryIdentity(record: [String: String], secret: String? = nil, systemKey: Data? = nil) -> String? {
        guard preferredApiKey(record: record) == nil else { return nil }
        if let directOAuth = record["oauth:bigmodel:access_token"], !directOAuth.isEmpty {
            return directOAuthHistoryIdentity(record: record, secret: secret, systemKey: systemKey)
        }
        if let linkedOAuth = record[GLMLinkedBigModel.credentialKey], !linkedOAuth.isEmpty,
           let plain = decrypt(linkedOAuth, secret: secret, systemKey: systemKey),
           let payload = GLMLinkedBigModel.parse(plain) {
            return payload.customerId
        }
        return nil
    }

    private static func directOAuthHistoryIdentity(record: [String: String], secret: String? = nil, systemKey: Data? = nil) -> String? {
        let parts = decryptZCodeOAuthRecord(record, secret: secret, systemKey: systemKey)
        guard let token = parts.token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else { return nil }
        guard let jsonString = parts.userInfoJSON, !jsonString.isEmpty,
              let info = (try? JSONSerialization.jsonObject(with: Data(jsonString.utf8))) as? [String: Any],
              let id = info["id"] as? String else { return nil }
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 宽松但足够的邮箱格式校验（x@y.z，总长 ≤254），防止把昵称/用户 ID 当邮箱展示
    static func isValidEmail(_ value: String) -> Bool {
        value.count <= 254 && value.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]{2,}$"#, options: .regularExpression) != nil
    }

    static func decrypt(_ s: String, secret: String? = nil, systemKey: Data? = nil) -> String? {
        if s.hasPrefix("enc:v2:os:") {
            guard let key = systemKey ?? ZCodeSystemKey.shared() else { return nil }
            return decryptV2OS(s, osKey: key)
        }
        guard s.hasPrefix("enc:v1:") else { return nil }
        let parts = s.dropFirst("enc:v1:".count)
            .split(separator: ".")
            .map { base64urlDecode(String($0)) }
        guard parts.count == 3, let iv = parts[0], let tag = parts[1], let ct = parts[2] else {
            return nil
        }
        let secret = secret ?? resolveSecret()
        let key = SymmetricKey(data: SHA256.hash(data: Data(secret.utf8)))
        guard let box = try? AES.GCM.open(
            AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: ct, tag: tag),
            using: key) else { return nil }
        return String(data: box, encoding: .utf8)
    }

    // enc:v2:os 的解密纯函数（systemKey 由调用方注入，self-test 可离线覆盖）。
    // 格式（与 zcode.cjs encrypt/open 逐字节一致）：
    //   "enc:v2:os:" + SHA256(key)hex前24位 + ":" + base64url(nonce) + "." + base64url(tag16) + "." + base64url(ct)
    static func decryptV2OS(_ s: String, osKey: Data) -> String? {
        let segs = s.dropFirst("enc:v2:".count).split(separator: ":", maxSplits: 2).map(String.init)
        guard segs.count == 3, segs[0] == "os",
              segs[1] == sha256HexPrefix(osKey, 24),
              let sealParts = segs[2].split(separator: ".").map({ base64urlDecode(String($0)) }) as? [Data?],
              sealParts.count == 3, let nonce = sealParts[0], let tag = sealParts[1], let ct = sealParts[2],
              nonce.count == 12, tag.count == 16 else { return nil }
        guard let box = try? AES.GCM.open(
            AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ct, tag: tag),
            using: SymmetricKey(data: osKey)) else { return nil }
        return String(data: box, encoding: .utf8)
    }

    static func sha256HexPrefix(_ data: Data, _ chars: Int) -> String {
        String(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(chars))
    }

    // 用户显式解锁：交互式读取 ZCode 系统密钥（触发系统授权框），成功即缓存。
    static func unlockZCodeKey() -> Bool {
        guard let key = ZCodeSystemKey.valueData(interactive: true) else { return false }
        ZCodeSystemKey.cache(key)
        return true
    }

    /// 凭据文件中是否有关键条目仍是 enc:v2:os:（决定启动时是否引导一次钥匙串授权）。
    static var needsV2Unlock: Bool {
        guard let record = credentialRecord() else { return false }
        return record.values.contains { $0.hasPrefix("enc:v2:os:") }
    }

    private static func resolveSecret() -> String {
        if let env = ProcessInfo.processInfo.environment["ZCODE_CREDENTIAL_SECRET"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return env
        }
        // 与 zcode.cjs 的 fallback 完全一致：os.platform() + os.homedir() + userInfo().username
        let platform = "darwin"
        let username = String(cString: getpwuid(getuid()).pointee.pw_name)
        return "zcode-credential-fallback:\(platform):\(NSHomeDirectory()):\(username)"
    }

    // ZCodeSystemKey 读取 keychain 值时复用同一 base64url 解码
    static func base64urlDecode(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        t += String(repeating: "=", count: (4 - t.count % 4) % 4)
        return Data(base64Encoded: t)
    }
}

// MARK: - 用量数据模型

/// quota/limit 返回的一条窗口限制（credit 额度）
struct LimitEntry {
    var label: String          // "5 小时窗口" / "7 天额度"
    var isFiveHour: Bool
    var limit: Double          // usage 字段 = 窗口总额度（credits）
    var used: Double           // currentValue
    var remaining: Double
    var usedRatio: Double      // 0..1（由 usage / remaining 推导，保证与剩余 credits 一致）
    var reset: Date?
    var usedRemainingRatio: Double { max(0, min(1, 1 - usedRatio)) }  // 剩余比例
}

/// model-usage 返回的时间窗统计
struct ModelUsage {
    var totalTokens: Double
    var totalCalls: Double
    var byModel: [(name: String, tokens: Double)]
}

/// Token 板块按模型明细：按用量降序、过滤 0，平局按名称排序保证稳定
enum TokenModelList {
    static func visible(_ models: [(name: String, tokens: Double)]) -> [(name: String, tokens: Double)] {
        models.filter { $0.tokens > 0 }
            .sorted { $0.tokens != $1.tokens ? $0.tokens > $1.tokens : $0.name < $1.name }
    }
}

/// 单日用量桶：tokens=nil 表示该自然日无任何记录（缺失），与「有记录的零日」严格区分，
/// 缺失日不参与比较（不得当 0 合成）。
struct GLMDayBucket: Equatable {
    let day: Date
    let tokens: Double?
}

/// Start Plan 通过 ZCode 自有网关计量，未进入 Coding Plan 的 model-usage。
/// balance 仅有额度桶累计值，周期统计必须使用本机逐次请求记录。
enum GLMStartPlanUsage {
    struct ReadFailure: Error {}

    struct Record {
        let startedAt: Date
        let model: String
        let tokens: Double
    }

    struct Snapshot {
        let records: [Record]

        func merging(_ usage: ModelUsage, from: Date, to: Date) -> ModelUsage {
            let included = records.filter { $0.startedAt >= from && $0.startedAt <= to }
            var models: [String: (name: String, tokens: Double)] = [:]
            for model in usage.byModel {
                let key = model.name.lowercased()
                let old = models[key]
                models[key] = (old?.name ?? model.name, (old?.tokens ?? 0) + model.tokens)
            }
            for record in included {
                let key = record.model.lowercased()
                let old = models[key]
                models[key] = (old?.name ?? record.model, (old?.tokens ?? 0) + record.tokens)
            }
            return ModelUsage(totalTokens: usage.totalTokens + included.reduce(0) { $0 + $1.tokens },
                              totalCalls: usage.totalCalls + Double(included.count),
                              byModel: models.keys.sorted().compactMap { models[$0] })
        }

        func merging(_ buckets: [GLMDayBucket], calendar: Calendar = .current) -> [GLMDayBucket] {
            var totals: [Date: Double] = [:]
            for record in records {
                totals[calendar.startOfDay(for: record.startedAt), default: 0] += record.tokens
            }
            // 官方缺失日仍为未知，不能用局部的赠送记录冒充完整日统计。
            return buckets.map { bucket in
                GLMDayBucket(day: bucket.day, tokens: bucket.tokens.map { $0 + (totals[bucket.day] ?? 0) })
            }
        }
    }

    static func load(from: Date, to: Date, databasePath: String = NSHomeDirectory()
                     + "/.zcode/cli/db/db.sqlite", calendar: Calendar = .current) throws -> Snapshot {
        guard FileManager.default.fileExists(atPath: databasePath) else { return Snapshot(records: []) }
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(databasePath, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { sqlite3_close(database) }
        guard opened == SQLITE_OK else { throw ReadFailure() }
        sqlite3_busy_timeout(database, 1_000)

        // 每个主键对应一次实际请求尝试。重试产生的额外消耗保留，付费订阅不重复计入。
        // provider_total_tokens 已包含缓存输入，不能再累加 cache_read_input_tokens。
        let query = """
            SELECT started_at, model_id, COALESCE(provider_total_tokens, computed_total_tokens)
            FROM model_usage
            WHERE provider_id IN ('account:bigmodel-start-plan', 'builtin:bigmodel-start-plan')
              AND started_at >= ? AND started_at <= ? AND status != 'running'
              AND COALESCE(provider_total_tokens, computed_total_tokens) > 0
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else {
            // 较早的 ZCode 尚未保存逐次请求表，保留原有服务端统计。
            if String(cString: sqlite3_errmsg(database)) == "no such table: model_usage" {
                return Snapshot(records: [])
            }
            throw ReadFailure()
        }
        // 日图的首日沿用官方自然日口径，周期总量再按精确的窗口起点筛选。
        sqlite3_bind_double(statement, 1, calendar.startOfDay(for: from).timeIntervalSince1970 * 1_000)
        sqlite3_bind_double(statement, 2, to.timeIntervalSince1970 * 1_000)
        var records: [Record] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            guard sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
                  let rawModel = sqlite3_column_text(statement, 1),
                  sqlite3_column_type(statement, 2) == SQLITE_INTEGER else { throw ReadFailure() }
            let tokens = sqlite3_column_double(statement, 2)
            let model = String(cString: rawModel).trimmingCharacters(in: .whitespacesAndNewlines)
            guard tokens.isFinite, tokens > 0, !model.isEmpty else { throw ReadFailure() }
            records.append(Record(startedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0) / 1_000),
                                  model: model, tokens: tokens))
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { throw ReadFailure() }
        return Snapshot(records: records)
    }
}

/// 模型速度卡 + 缓存命中卡的本机只读统计（一次窗口查询同时产出两组数据）。
/// 数据事实（2026-11-15 实测，docs/plans/2026-11-15-speed-cache-cards.md）：
/// - 表 `model_usage` 每行 = 一次实际请求尝试（重试各占一行），时间戳为毫秒。
/// - 近 7 天 decode 速度基线：glm-5.3-flashx 153.2 tok/s/首字 2.3s、GLM-5.3-Flash 58.1/3.9s、
///   k3.1-pro 39.7/8.7s、claude-sonnet-5-5 130.6/6.4s；GLM-5.3-Flash 有 2354 请求仅 1712 个
///   有效速度样本（73%）——tok/s 只基于有效速度样本计算，非流式/失败的请求不参与。
/// - `input_tokens` 即总输入、已包含缓存部分（cache_read_input_tokens ⊆ input_tokens，
///   13739 行含缓存样本中 cache_read > input 反例为 0）；`cache_creation_input_tokens`
///   本机当前全为 0，但实现不得假设恒为 0，按字段语义并入输入侧理解。
/// - 近 7 天缓存基线：GLM-5.3-Flash 96%（316.3M/328.4M）、k3.1-pro 98%、glm-5.3-flashx 97%、
///   claude-sonnet-5-5 76%（24.0M/31.8M）；个别模型整窗无缓存 → 显示 `—` 而非 0%。
/// 口径（实现逐条对齐计划，不得自行发挥）：
/// - 剔除行：`cancelled_by_user = 1`、`status = 'running'`；模型按小写分组，显示名保留
///   首次（最早）出现的大小写（对齐 GLMStartPlanUsage.merging 约定）。
/// - decode 速度 = 1000 × SUM(output_tokens) / SUM(completed_at − first_token_at)，按模型
///   分组加权汇总，不做单请求平均；有效样本 = first_token_at 非空且 completed_at > first_token_at
///   且 output_tokens > 0。
/// - TTFT = AVG(time_to_first_token_ms)，仅统计 > 0 的行；显示一位小数秒，tok/s 显示整数。
/// - 命中率 = SUM(cache_read)/SUM(input)（input 为含缓存的总输入，整体行 = 全模型合计比值）；
///   `input_tokens ≤ 0` 的行不进任何分母；整窗无 cache_read>0 且 cache_creation>0 的模型
///   命中率为 nil（界面显示 `—`，与真实 0% 严格区分）。
/// - 缺表/库不存在 → 空快照（旧版 ZCode 合法状态）；schema 不识别（缺列/字段类型异常）→
///   ReadFailure 明确异常态，绝不静默置零。
/// - 2026-11-15 视觉对齐修订：明细行统计文案拆为两列右对齐（速度「tok/s|首字」、
///   缓存「命中|输入」），不再以 " · " 连接整串；仅文案函数返回形态变化，口径不变。
enum GLMLocalModelStats {
    struct ReadFailure: Error {}

    /// 两卡共享的统计周期；窗口起点日界对齐 Start Plan 读取器（本地自然日 0 点起算）
    enum Period: Int, CaseIterable {
        case today = 0, sevenDays = 1, thirtyDays = 2

        var label: String {
            switch self {
            case .today: return "今天"
            case .sevenDays: return "近 7 天"
            case .thirtyDays: return "近 30 天"
            }
        }

        /// 窗口起点：今天 = 本地自然日 0 点；滚动窗 = now−7/30 天（load 内再做 startOfDay 对齐）
        func windowStart(now: Date, calendar: Calendar = .current) -> Date {
            switch self {
            case .today: return calendar.startOfDay(for: now)
            case .sevenDays: return now.addingTimeInterval(-7 * 86_400)
            case .thirtyDays: return now.addingTimeInterval(-30 * 86_400)
            }
        }

        /// 空窗口文案（计划 UI 规格）：今天周期显示「今日样本不足」/「今日暂无数据」，均不算异常；
        /// 非 today 周期用通用文案，不把别的周期误标成「今日」。
        var emptySpeedText: String { self == .today ? "今日样本不足" : "样本不足" }
        var emptyCacheText: String { self == .today ? "今日暂无数据" : "暂无数据" }
    }

    /// 单个模型（或缓存卡「整体」行）在一个窗口内的统计
    struct ModelRow: Equatable {
        let name: String              // 首次出现的显示名（大小写保留）
        let requests: Int             // 通用剔除后的请求总数（有效样本占比的排障参考）
        let decodeSamples: Int        // 有效速度样本数
        let decodeTps: Double?        // 1000×Σ输出/Σ毫秒；无有效样本 → nil
        let avgTtftMs: Double?        // AVG(time_to_first_token_ms)，仅统计 > 0；无 → nil
        let outputTokens: Double      // 窗口内全部纳入行的输出合计（速度卡排序依据）
        let inputTokens: Double       // input_tokens>0 行的输入合计（已含缓存；缓存卡排序依据）
        let cacheReadTokens: Double   // input_tokens>0 行的缓存读取合计
        let cacheHitRate: Double?     // Σcache_read/Σinput；无缓存活动 → nil（显示 —）
    }

    /// 一次窗口查询的产出。rows 保持时序首现顺序；两卡各自取所需过滤与排序，
    /// 共用同一份结果（一次 SQL 同时喂两张卡）。
    struct Snapshot: Equatable {
        let rows: [ModelRow]
        let overall: ModelRow?        // 缓存卡置顶「整体」行；窗口无行 → nil

        /// 速度卡行：窗口内有输出 Token 的模型，按 output_tokens 降序（平局按名称稳定展示）
        func speedRows() -> [ModelRow] {
            rows.filter { $0.outputTokens > 0 }
                .sorted { $0.outputTokens != $1.outputTokens
                    ? $0.outputTokens > $1.outputTokens
                    : $0.name.lowercased() < $1.name.lowercased() }
        }

        /// 缓存卡行：窗口内有输入量的模型，按 input_tokens 降序（缓存与输入量直接相关）
        func cacheRows() -> [ModelRow] {
            rows.filter { $0.inputTokens > 0 }
                .sorted { $0.inputTokens != $1.inputTokens
                    ? $0.inputTokens > $1.inputTokens
                    : $0.name.lowercased() < $1.name.lowercased() }
        }
    }

    /// 速度卡行统计文案，拆两列返回，等宽数字字体下各列在 statsLine 固定列宽内右对齐成列。
    /// 列A = "153 tok/s"（无有效样本 → "—"）；列B = "首字2.3s"（无 TTFT → "—"）。
    /// tok/s 只基于有效速度样本；decodeSamples 保留在读取器输出中供排障与回归使用。
    static func speedStat(_ row: ModelRow) -> (speed: String, ttft: String) {
        let speed = row.decodeTps.map { "\(Int($0.rounded())) tok/s" } ?? "—"
        let ttft = row.avgTtftMs.flatMap { $0.isFinite ? String(format: "首字%.1fs", $0 / 1_000) : nil } ?? "—"
        return (speed, ttft)
    }

    /// 缓存卡行统计文案，拆两列：列A = "96% 命中"（无缓存活动模型 → "— 命中"，与 0% 区分）；
    /// 列B = "输入328M"
    static func cacheStat(_ row: ModelRow) -> (hit: String, input: String) {
        let hit = row.cacheHitRate.map { Fmt.pct($0) + " 命中" } ?? "— 命中"
        return (hit, "输入\(Fmt.compactTokens(row.inputTokens))")
    }

    /// 读取一个时间窗的统计（两卡共享一次查询）。只读打开 + busy timeout 1s；
    /// 库文件不存在或 model_usage 缺表 → 空快照（旧版 ZCode 合法状态）；表存在但缺列或
    /// 字段类型不识别 → ReadFailure（明确异常态，绝不静默置零）。
    static func load(from: Date, to: Date,
                     databasePath: String = NSHomeDirectory() + "/.zcode/cli/db/db.sqlite",
                     calendar: Calendar = .current) throws -> Snapshot {
        guard FileManager.default.fileExists(atPath: databasePath) else { return Snapshot(rows: [], overall: nil) }
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(databasePath, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { sqlite3_close(database) }
        guard opened == SQLITE_OK else { throw ReadFailure() }
        sqlite3_busy_timeout(database, 1_000)
        let startMs = calendar.startOfDay(for: from).timeIntervalSince1970 * 1_000
        return try queryWindows(windows: [(0, startMs)], to: to, database: database)[0]
            ?? Snapshot(rows: [], overall: nil)
    }

    /// 一次刷新的三个周期共用一个只读连接与单次 SQLite 查询（按近 30 天最大窗口扫描一次，
    /// 游标单次遍历按 started_at 同时累计到三个独立累加器）。每个周期各自维护独立的 order 与
    /// displayName，确保与逐周期独立 load 逐字节等价。
    static func loadAll(now: Date,
                        databasePath: String = NSHomeDirectory() + "/.zcode/cli/db/db.sqlite",
                        calendar: Calendar = .current) throws -> [Period: Snapshot] {
        guard FileManager.default.fileExists(atPath: databasePath) else {
            return Dictionary(uniqueKeysWithValues: Period.allCases.map { ($0, Snapshot(rows: [], overall: nil)) })
        }
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(databasePath, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { sqlite3_close(database) }
        guard opened == SQLITE_OK else { throw ReadFailure() }
        sqlite3_busy_timeout(database, 1_000)
        let windows = Period.allCases.map { period -> (Period, Double) in
            let from = period.windowStart(now: now, calendar: calendar)
            return (period, calendar.startOfDay(for: from).timeIntervalSince1970 * 1_000)
        }
        return try queryWindows(windows: windows, to: now, database: database)
    }

    private struct Accum {
        var displayName: String
        var requests = 0
        var samples = 0
        var outputTokens: Double = 0
        var sampleOutput: Double = 0
        var sampleDurationMs: Double = 0
        var ttftSum: Double = 0
        var ttftCount = 0
        var inputTokens: Double = 0
        var cacheReadTokens: Double = 0
        var hasCacheActivity = false
    }

    private struct WindowAccumulator {
        let startMs: Double
        var order: [String] = []
        var accums: [String: Accum] = [:]

        mutating func add(key: String, model: String, output: Double,
                          firstToken: Double?, completed: Double?, ttft: Double?,
                          input: Double, cacheRead: Double, cacheCreation: Double) {
            if accums[key] == nil { order.append(key); accums[key] = Accum(displayName: model) }
            var accum = accums[key]!
            accum.requests += 1
            accum.outputTokens += output
            // 有效速度样本：first_token_at 非空且 completed_at > first_token_at 且 output_tokens > 0
            if let firstToken, let completed, completed > firstToken, output > 0 {
                accum.samples += 1
                accum.sampleOutput += output
                accum.sampleDurationMs += completed - firstToken
            }
            // TTFT 仅统计 > 0 的行
            if let ttft, ttft > 0 { accum.ttftSum += ttft; accum.ttftCount += 1 }
            // 缓存活动 = 任一纳入行 cache_read>0 或 cache_creation>0（与 input 行数无关，计划口径字面）
            if cacheRead > 0 || cacheCreation > 0 { accum.hasCacheActivity = true }
            // input_tokens ≤ 0 的行不进任何分母/分子（除零守卫）
            if input > 0 {
                accum.inputTokens += input
                accum.cacheReadTokens += cacheRead
            }
            accums[key] = accum
        }

        func buildSnapshot() -> Snapshot {
            let rows = order.map { key -> ModelRow in
                let a = accums[key]!
                return ModelRow(name: a.displayName,
                                requests: a.requests,
                                decodeSamples: a.samples,
                                decodeTps: a.samples > 0 ? 1_000 * a.sampleOutput / a.sampleDurationMs : nil,
                                avgTtftMs: a.ttftCount > 0 ? a.ttftSum / Double(a.ttftCount) : nil,
                                outputTokens: a.outputTokens,
                                inputTokens: a.inputTokens,
                                cacheReadTokens: a.cacheReadTokens,
                                cacheHitRate: a.hasCacheActivity && a.inputTokens > 0
                                    ? a.cacheReadTokens / a.inputTokens : nil)
            }
            if rows.isEmpty { return Snapshot(rows: [], overall: nil) }
            let totalInput = rows.reduce(0.0) { $0 + $1.inputTokens }
            let totalCacheRead = rows.reduce(0.0) { $0 + $1.cacheReadTokens }
            let anyActivity = order.contains { accums[$0]!.hasCacheActivity }
            let overall = ModelRow(name: "整体",
                                   requests: rows.reduce(0) { $0 + $1.requests },
                                   decodeSamples: rows.reduce(0) { $0 + $1.decodeSamples },
                                   decodeTps: nil, avgTtftMs: nil,
                                   outputTokens: rows.reduce(0.0) { $0 + $1.outputTokens },
                                   inputTokens: totalInput,
                                   cacheReadTokens: totalCacheRead,
                                   cacheHitRate: anyActivity && totalInput > 0 ? totalCacheRead / totalInput : nil)
            return Snapshot(rows: rows, overall: overall)
        }
    }

    /// 单次 SQL 扫描驱动单个或多个时间窗的聚合（按 started_at ASC 升序读取，
    /// 每个窗口各自维护独立的 order 与 displayName，保证首现大小写口径与独立查询一致）。
    private static func queryWindows<Key: Hashable>(
        windows: [(Key, Double)],
        to: Date,
        database: OpaquePointer?
    ) throws -> [Key: Snapshot] {
        guard let minStartMs = windows.map(\.1).min() else { return [:] }
        // 通用剔除（计划口径）：cancelled_by_user=1 与 status='running' 的行不进任何统计；
        // 按时间升序读取，保证模型显示名保留首次（最早）出现的大小写。
        let query = """
            SELECT started_at, model_id, status, cancelled_by_user, output_tokens,
                   first_token_at, completed_at, time_to_first_token_ms,
                   input_tokens, cache_read_input_tokens, cache_creation_input_tokens
            FROM model_usage
            WHERE started_at >= ? AND started_at <= ?
              AND COALESCE(cancelled_by_user, 0) != 1
              AND COALESCE(status, '') != 'running'
            ORDER BY started_at ASC
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else {
            // 尚无逐次请求表的旧版 ZCode → 空态；表结构不识别（缺列）→ 明确失败，不静默造 0
            if String(cString: sqlite3_errmsg(database)) == "no such table: model_usage" {
                return Dictionary(uniqueKeysWithValues: windows.map { ($0.0, Snapshot(rows: [], overall: nil)) })
            }
            throw ReadFailure()
        }
        // 日界对齐 Start Plan 读取器：窗口首日按本地自然日 0 点准入
        sqlite3_bind_double(statement, 1, minStartMs)
        sqlite3_bind_double(statement, 2, to.timeIntervalSince1970 * 1_000)
        var buckets = windows.map { WindowAccumulator(startMs: $0.1) }
        func cell(_ index: Int32) throws -> Double? {
            switch sqlite3_column_type(statement, index) {
            case SQLITE_INTEGER, SQLITE_FLOAT: return sqlite3_column_double(statement, index)
            case SQLITE_NULL: return nil
            default: throw ReadFailure()   // 字段类型不识别 = schema 守卫，不静默造 0
            }
        }
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            guard sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
                  let rawModel = sqlite3_column_text(statement, 1) else { throw ReadFailure() }
            let startedAtMs = sqlite3_column_double(statement, 0)
            let model = String(cString: rawModel).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !model.isEmpty else { throw ReadFailure() }
            let output = try cell(4) ?? 0
            let firstToken = try cell(5)
            let completed = try cell(6)
            let ttft = try cell(7)
            let input = try cell(8) ?? 0
            let cacheRead = try cell(9) ?? 0
            let cacheCreation = try cell(10) ?? 0
            let key = model.lowercased()
            for i in buckets.indices where startedAtMs >= buckets[i].startMs {
                buckets[i].add(key: key, model: model, output: output,
                               firstToken: firstToken, completed: completed, ttft: ttft,
                               input: input, cacheRead: cacheRead, cacheCreation: cacheCreation)
            }
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { throw ReadFailure() }
        var results: [Key: Snapshot] = [:]
        for (i, window) in windows.enumerated() {
            results[window.0] = buckets[i].buildSnapshot()
        }
        return results
    }
}

// MARK: - 每日用量（近 30 天，含今日未走完的部分累计）
//
// 数据来源：30 天慢刷新的 model-usage 响应 + 本机 Start Plan 逐次用量，不新增请求/定时器。
// 真实接口口径（2026-11-06 只读验收，主会话探针，与 totalUsage 逐日求和精确配平）：
// granularity=daily，x_time 为本地自然日 "yyyy-MM-dd" 标签（30 天窗返回 31 个、
// 严格递增、零缺口、首标签=请求起点日），modelDataList[].tokensUsage 与标签按下标对齐。
// 2026-11-07 起窗口含今日（对齐 KimiUsage/CodexUsage 的「今日」口径），不再止于昨日：
// 今日柱随当日用量增长，比较条同口径（今日 vs 昨日、含今日的 7 日 vs 再前 7 日）。
// 公开实现（CodexBar zai.js）的小时粒度假设与真实响应不符——以验收口径为准。
// 字段依据公开实现交叉证实（CodexBar Sources/CodexBarCore/Resources/Plugins/zai.js：
// data.x_time 时间标签数组 + data.modelDataList[].tokensUsage 与其按下标对齐）；
// 官方 glm-plan-usage 插件对同一响应只 dump 不解析，官方 schema 未公开——
// 真实接口 Gate 未验证，字段缺失/畸形时生产界面显示明确空态（暂不可用/数据不足），绝不造 0。

enum GLMDailyUsage {
    /// 真实接口 Gate：已于 2026-11-06 主会话只读验收确认（本机凭据一次 GET model-usage，
    /// 30 天窗）：HTTP/code 200，data.granularity=daily，x_time 为本地自然日 "yyyy-MM-dd"
    /// 标签（31 个、严格递增、零缺口、首标签=请求起点日、含今日部分累计），
    /// modelDataList[].tokensUsage 与标签按下标对齐且无 null/负值/重名模型，
    /// 逐日求和与 totalUsage.totalTokensUsage 精确配平。此前官方插件对响应只 dump
    /// 不解析、公开实现的小时粒度假设与真实不符，故当时保持空态直到验收。
    /// 解析失败/口径漂移时上层整体拒绝进入空态，绝不造 0。
    static let productionGateConfirmed = true

    /// 严格解析出的日序列：times 与 totals 等长且按时间严格递增
    struct Timeline {
        let times: [Date]
        let totals: [Double]
    }

    /// model-usage 响应 → 日序列。任一异常整体拒绝（返回 nil）：
    /// 标签缺失/非字符串/格式不符/时间重复乱序、tokensUsage 缺失/长度不齐/
    /// null/负值/非有限值、modelDataList 缺失或为空——未知日不得当 0。
    /// 标签为日粒度 "yyyy-MM-dd"（2026-11-06 只读验收口径，granularity=daily）；
    /// 解析失败即整体拒绝进入空态，不猜测。
    static func parseTimeline(_ data: [String: Any], timeZone: TimeZone = .current) -> Timeline? {
        guard let rawLabels = data["x_time"] as? [Any], !rawLabels.isEmpty else { return nil }
        guard let rawModels = data["modelDataList"] as? [[String: Any]], !rawModels.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = timeZone
        var times: [Date] = []
        times.reserveCapacity(rawLabels.count)
        for raw in rawLabels {
            // round-trip 校验：ICU 对分隔符/补零宽松（"2026/11/05" 也能被 "yyyy-MM-dd" 解析），
            // 必须反向格式化后与原文全等，确保标签确实是规定格式，不靠猜
            guard let text = raw as? String, let date = formatter.date(from: text),
                  formatter.string(from: date) == text else { return nil }
            if let last = times.last, date <= last { return nil }   // 严格递增：重复/乱序直接拒绝
            times.append(date)
        }
        var totals = [Double](repeating: 0, count: times.count)
        var seenModelNames = Set<String>()
        for model in rawModels {
            guard let values = model["tokensUsage"] as? [Any], values.count == times.count else { return nil }
            // 同名模型重复行可能把同一用量计入两次（与 totalUsage 配不平且无法归因），整体拒绝
            let name = model["modelName"] as? String ?? "?"
            guard seenModelNames.insert(name).inserted else { return nil }
            for (index, raw) in values.enumerated() {
                guard let number = GLMNumber.finite(raw), number >= 0 else { return nil }
                let next = totals[index] + number
                guard next.isFinite else { return nil }   // 求和溢出（inf）按无效序列拒绝
                totals[index] = next
            }
        }
        return Timeline(times: times, totals: totals)
    }

    /// 日序列 → 最近 days 个自然日桶（旧→新，含今日未走完的部分累计；
    /// 2026-11-07 起不再止于昨日，对齐 KimiUsage/CodexUsage 的「今日」口径）。
    /// 日粒度直映射（2026-11-06 只读验收确认服务端按本地自然日汇总，无需本地小时网格/DST 推断）：
    /// - 桶范围 = today-(days-1) ... today；今日柱为当日部分累计（随用时增长）；窗口外的标签丢弃；
    /// - coverageStart（请求窗口起点）所在日按自然日对齐后准入——服务端日标签
    ///   即该自然日的汇总（今日为部分累计），不再按小时覆盖率判缺失；
    /// - 桶范围内序列缺失的日期 → tokens=nil（数据不足），绝不补 0。
    /// 注意：timeline 求和与响应 totalUsage（周期表数字）不承诺配平，两者来源独立。
    static func frame(from timeline: Timeline, calendar: Calendar = .current,
                      now: Date, days: Int = 30, coverageStart: Date? = nil) -> [GLMDayBucket]? {
        guard days > 0 else { return nil }
        guard let todayStart = calendar.date(from: calendar.dateComponents([.year, .month, .day], from: now)),
              let oldest = calendar.date(byAdding: .day, value: -(days - 1), to: todayStart) else { return nil }
        var sums: [Date: Double] = [:]
        for (index, raw) in timeline.times.enumerated() {
            guard timeline.totals[index].isFinite else { return nil }
            let day = calendar.startOfDay(for: raw)
            let admissible = day >= oldest && day <= todayStart
                && (coverageStart == nil || day >= calendar.startOfDay(for: coverageStart!))
            if admissible { sums[day] = timeline.totals[index] }
        }
        var buckets: [GLMDayBucket] = []
        buckets.reserveCapacity(days)
        for offset in 0..<days {
            guard let day = calendar.date(byAdding: .day, value: offset - (days - 1), to: todayStart) else { return nil }
            buckets.append(GLMDayBucket(day: day, tokens: sums[day]))
        }
        return buckets
    }
}

/// 每日两项比较的纯逻辑（PRD §6.3，实现规则不进界面脚注）：
/// 百分比 = (当前 − 基期) / 基期 × 100%，一位小数；双方 0 或 |pct|<0.05 → 持平；
/// 基期 0 且当前 > 0 → 「新增 N」；任一必要日缺失 → 「数据不足」。
enum GLMUsageComparison {
    enum Direction { case increase, decrease, neutral }
    enum Outcome: Equatable {
        case percent(String)   // "+7.4%" / "-3.2%"（中性展示，不暗示增减好坏）
        case flat              // 持平
        case added(String)     // 新增 1.2K
        case insufficient      // 数据不足

        var text: String {
            switch self {
            case .percent(let value), .added(let value): return value
            case .flat: return "持平"
            case .insufficient: return "数据不足"
            }
        }

        /// 非数值结果（持平/数据不足）在比较条中用弱化色，数值结果用正常强调色
        var isMuted: Bool {
            switch self {
            case .percent, .added: return false
            case .flat, .insufficient: return true
            }
        }

        var direction: Direction {
            switch self {
            case .percent(let value): return value.hasPrefix("-") ? .decrease : .increase
            case .added: return .increase
            case .flat, .insufficient: return .neutral
            }
        }
    }

    /// 窗口求和：任一日缺失（tokens=nil）→ nil（缺失不能当 0 参与比较）
    static func sum(_ buckets: [GLMDayBucket]) -> Double? {
        guard !buckets.isEmpty else { return nil }
        var total: Double = 0
        for bucket in buckets {
            guard let tokens = bucket.tokens else { return nil }
            total += tokens
        }
        return total
    }

    static func outcome(current: Double?, base: Double?) -> Outcome {
        guard let current = current, let base = base else { return .insufficient }
        if current == 0 && base == 0 { return .flat }
        if base == 0 { return .added("新增 \(Fmt.tokens(current))") }
        let pct = (current - base) / base * 100
        if abs(pct) < 0.05 { return .flat }   // |pct|<0.05 归持平：一位小数下防显示 "-0.0%"
        return .percent(String(format: "%+.1f%%", pct))
    }

    /// 面板两项比较：D=最后一日（今日，未走完的部分累计，与柱图末端一致）；
    /// 较昨日 = 今日 vs 昨日；较前 7 天 = 含今日的 7 日 vs 再前 7 日（14 日全覆盖才比较）
    static func dailyPair(buckets: [GLMDayBucket]) -> (dayOnDay: Outcome, weekOnWeek: Outcome) {
        let dayOnDay = outcome(current: buckets.last?.tokens,
                               base: buckets.count >= 2 ? buckets[buckets.count - 2].tokens : nil)
        let weekCurrent = buckets.count >= 7 ? sum(Array(buckets.suffix(7))) : nil
        let weekBase = buckets.count >= 14 ? sum(Array(buckets.suffix(14).prefix(7))) : nil
        return (dayOnDay, outcome(current: weekCurrent, base: weekBase))
    }
}

struct ToolUsage {
    var networkSearch: Double
    var webRead: Double
}

/// 重置卡（官方名：额度重置卡）：按窗口类型分组的未过期卡到期时间（已过滤 expire_at <= now）
struct ResetCards {
    var fiveHour: [Date]?
    var week: [Date]?

    func availableCount(now: Date) -> Int? {
        guard let fiveHour = fiveHour, let week = week else { return nil }
        return GLMFreshness.availableCards(fiveHour, now: now).count
            + GLMFreshness.availableCards(week, now: now).count
    }
}

/// 重置卡类型（服务器 reset_type 取值）
enum ResetCardType: String {
    case fiveHour = "FIVE_HOUR"
    case week = "WEEK"
    var displayName: String { self == .fiveHour ? "5 小时重置卡" : "周重置卡" }
}

/// 使用重置卡的结果：retryable=true 表示结果未知（网络/5xx/响应不完整），保留同一幂等 key 重试不会重复扣卡
struct ResetUseOutcome {
    var used: Bool
    var error: String?
    var retryable: Bool
}

/// 重置卡幂等 key 的跨进程持久化：「结果未知」后进程可能被 launchd 重启，key 只存内存会在
/// 重启边界失效、重试生成新 key 导致重复扣卡。文件仅含 类型→{key, createdAt}，不含任何凭据。
enum GLMPendingResetStore {
    /// 未决 key 保留期：幂等复用只需覆盖结果未知后的短期重试，超期自动剪枝
    static let retention: TimeInterval = 7 * 24 * 3600

    struct Entry: Equatable {
        let key: String
        let createdAt: Date
    }

    static func load(dir: String, now: Date = Date()) -> [String: Entry] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: dir + "/pending-resets.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var out: [String: Entry] = [:]
        for (type, value) in obj {
            guard let entry = value as? [String: Any],
                  let key = entry["key"] as? String, !key.isEmpty,
                  let at = entry["at"] as? Double,
                  now.timeIntervalSince1970 - at < retention else { continue }
            out[type] = Entry(key: key, createdAt: Date(timeIntervalSince1970: at))
        }
        return out
    }

    static func save(_ keys: [String: Entry], dir: String) {
        var obj: [String: [String: Any]] = [:]
        for (type, e) in keys {
            obj[type] = ["key": e.key, "at": e.createdAt.timeIntervalSince1970]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // .atomic：写盘中途被杀不留半截文件——半截文件会让 load 兜底清空未决 key，恰是本功能要防的重复扣卡窗口
        try? data.write(to: URL(fileURLWithPath: dir + "/pending-resets.json"), options: [.atomic])
    }
}

// 套餐身份仅来自明确的服务端名称或额度等级；颜色与用量告警相互独立。
enum GLMPlanTier: Equatable {
    case free, trial, lite, pro, max, teamStandard, teamAdvanced, unknown

    var title: String? {
        switch self {
        case .free: return "Free"
        case .trial: return "Trial"
        case .lite: return "Lite"
        case .pro: return "Pro"
        case .max: return "Max"
        case .teamStandard: return "Team Standard"
        case .teamAdvanced: return "Team Advanced"
        case .unknown: return nil
        }
    }
    static func subscription(_ name: String?) -> GLMPlanTier {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return .unknown }
        let normalized = name.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        switch normalized {
        case "free", "glm coding free", "glm coding plan free": return .free
        case "start", "trial", "glm coding start", "glm coding trial", "glm coding plan start", "glm coding plan trial": return .trial
        case "lite", "glm coding lite", "glm coding plan lite", "glm coding lite v1", "glm coding lite v2", "v1 lite", "v2 lite", "glm coding v1 lite", "glm coding v2 lite": return .lite
        case "pro", "glm coding pro", "glm coding plan pro", "glm coding pro v1", "glm coding pro v2", "v1 pro", "v2 pro", "glm coding v1 pro", "glm coding v2 pro": return .pro
        case "max", "glm coding max", "glm coding plan max", "glm coding max v1", "glm coding max v2", "v1 max", "v2 max", "glm coding v1 max", "glm coding v2 max": return .max
        case "team standard", "glm coding team standard", "glm coding plan team standard": return .teamStandard
        case "team advanced", "glm coding team advanced", "glm coding plan team advanced": return .teamAdvanced
        default: return .unknown
        }
    }
    static func quota(_ level: String?) -> GLMPlanTier {
        switch level?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "lite": return .lite
        case "pro": return .pro
        case "max": return .max
        default: return .unknown
        }
    }
    // 订阅等级固定色；不依赖额度、告警或外观模式。
    var theme: NSColor {
        let rgb: (CGFloat, CGFloat, CGFloat)
        switch self {
        case .free: rgb = (148,155,166)        // #949BA6
        case .trial: rgb = (22,166,161)       // #16A6A1
        case .lite: rgb = (40,135,232)        // #2887E8
        case .pro: rgb = (139,92,246)         // #8B5CF6
        case .max, .teamStandard: rgb = (226,162,58) // #E2A23A
        case .teamAdvanced: rgb = (228,107,69) // #E46B45
        case .unknown: rgb = (148,155,166)
        }
        return NSColor(srgbRed: rgb.0/255, green: rgb.1/255, blue: rgb.2/255, alpha: 1)
    }
    var foreground: NSColor { theme }
    static func resolve(subscription: SubscriptionInfo?, subscriptionFresh: Bool, level: String?, levelFresh: Bool) -> GLMPlanTier {
        let sub = subscriptionFresh ? self.subscription(subscription?.name) : .unknown
        if sub != .unknown { return sub }
        return levelFresh ? quota(level) : .unknown
    }
}

/// 套餐订阅信息（subscription/list）
struct SubscriptionInfo {
    var name: String
    var expireDate: Date?
}

struct UsageData {
    var fiveHour: LimitEntry?
    var week: LimitEntry?
    var level: String?                 // 套餐等级 lite/pro/max...
    var tokensToday: ModelUsage?
    var tokens7d: ModelUsage?
    var tokens30d: ModelUsage?
    var dailyTokens: [GLMDayBucket]?   // 每日用量：近 30 自然日桶含今日部分累计（缺失日=nil≠0；Gate 已于 2026-11-06 验收开启）
    var dailyCredits: [String: Double]? // 每日 credits（本周期额度分配图；键 "yyyy-MM-dd"，Asia/Shanghai 自然日）
    var dailyCreditsError: String?
    var dailyTokensError: String?      // 仅用于 freshness 保留旧值，界面不显示技术错误
    var accountEmail: String?          // 头部可选邮箱（仅现有凭据内可靠可得；绝不写 status.json/日志）
    var accountEmailIsZCode = false     // 手动套餐连接时只表示 ZCode 身份，不代表套餐 Key 的身份
    var tools30d: ToolUsage?
    var resetCards: ResetCards?        // 重置卡（额度重置卡）可用列表
    var resetCardsError: String?
    var subscription: SubscriptionInfo?
    var subscriptionSucceeded = false
    var quotaError: String?
    var tokensError: String?
    var fiveHourError: String?
    var weekError: String?
    var fiveHourWarning: String?
    var weekWarning: String?
    var tokensTodayError: String?
    var tokens7dError: String?
    var tokens30dError: String?
    var toolsError: String?
    var fiveHourCardsError: String?
    var weekCardsError: String?
    var subscriptionError: String?
}

// MARK: - 本周期额度分配（周重置周期 × 每日 credits：实际/静态预设/动态预设 三柱）
//
// 数据口径（2026-11-12 只读验收，本机凭据 GET credit-usage/activity?type=1）：
// - series 按自然日给出 totalCredits（字符串小数）与 date（"yyyy-MM-dd"），请求范围内
//   无缺口，未发生/未用日明确为 0；timezone 字段固定 Asia/Shanghai（日界口径）；
// - 每日 credits 是自然日口径，而重置点在日内某时刻（如 14:20）：周期 [reset−7d, reset)
//   横跨 8 个自然日——首（周期起点日下午）尾（重置日上午）各一个部分天 + 中间 6 个整天，
//   且首尾两天相差整 7 天、必为同星期几。本图把 8 个自然日投影成 7 根柱：D1 = 重置日−7
//   的自然日 .. D7 = 重置日−1 的自然日（固定分组，完全由重置日决定、不随今天滑动），
//   D1 = 周期起点日下午 + 重置日上午（同星期几拼接；后者仅在重置日 14:20 前的半天窗口
//   存在，14:20 后即换新周期）——减法推导（周期已用 − D2..D7 之和）自动完成拼接，总量
//   与官方周已用严格配平；重置日当天不单独立柱（14:20 后它的 series 值混入下一周期，
//   不可用），D2..D7 完整落在周期内直接可用；
// - 赠送用量（Start Plan）不消耗周额度，经对账确认 series 与周已用口径一致。
// 权重：工作日 18% × 5 + 周末（周六/周日）5% × 2 = 100%（任意连续 7 个自然日恰含
// 每个星期几各一次，故权重和恒为 1，与重置锚点无关）。

/// 单日三柱：实际（credits）、静态预设（总额度 × 当日权重）、动态预设（已过天 = 当天
/// 早上的预算递推值；未来天 = 当前剩余按预设比例一次性分给的快照值，同星期几等高）
struct GLMCycleDay: Equatable {
    let date: Date
    let isWeekend: Bool
    let weight: Double
    let preset: Double
    let actual: Double?    // nil = 未来日（尚未发生）或数据缺口（后续动态一并不可信）
    let dynamic: Double?   // nil = 前置实际缺口导致无法递推；周期预算耗尽后为 0（合法值非缺口）
}

struct GLMCycleBudget: Equatable {
    let days: [GLMCycleDay]   // 恰 7 天，旧→新；D1 = 重置日−7（同星期几拼接柱）、D7 = 重置日−1
    let limit: Double
    let used: Double          // 周期已用（quota 接口权威值）
    let reset: Date

    static let weekdayWeight = 0.18
    static let weekendWeight = 0.05

    /// 当日权重（工作日 18% / 周末 5%）；重置日上午的今日柱 fallback 与 build 共用口径
    static func dayWeight(_ date: Date, calendar: Calendar = .current) -> Double {
        let w = calendar.component(.weekday, from: date)
        return (w == 1 || w == 7) ? weekendWeight : weekdayWeight
    }

    /// series 字典的日期键（yyyy-MM-dd，本地时区）；与 build 内部 keyFormatter 同一格式
    static func seriesKey(for date: Date, calendar: Calendar = .current) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        df.timeZone = calendar.timeZone
        return df.string(from: date)
    }

    /// 纯函数：任一异常返回 nil，调用处按「暂无数据」降级，不造数
    static func build(limit: Double, used: Double, reset: Date?, now: Date,
                      daily: [String: Double]?, calendar: Calendar = .current) -> GLMCycleBudget? {
        guard limit > 0, used >= 0, let reset = reset, reset > now,
              reset.timeIntervalSince(now) <= 7 * 86400 else { return nil }
        let today = calendar.startOfDay(for: now)
        // 分组锚点：固定 D1 = 重置日−7 的自然日、D7 = 重置日−1（7 柱投影 8 自然日周期，
        // 见上方口径注释）。分组完全由重置日决定、不随今天滑动——周期刚开始时 guard 已
        // 保证 today ≥ D1（reset−now ≤ 7 天 ⇒ now 落在周期内），今天必然在组内或组已收尾；
        // 重置日上午（today = 重置日）今天不在组内，D1 由减法推导自动并入当天上午的量。
        let first = calendar.startOfDay(for: reset.addingTimeInterval(-7 * 86400))

        // series 日期键与本地自然日对齐（目标场景本地时区 = Asia/Shanghai）
        let keyFormatter = DateFormatter()
        keyFormatter.locale = Locale(identifier: "en_US_POSIX")
        keyFormatter.dateFormat = "yyyy-MM-dd"
        keyFormatter.timeZone = calendar.timeZone

        func weekday(_ date: Date) -> Int { calendar.component(.weekday, from: date) }
        func isWeekend(_ date: Date) -> Bool { weekday(date) == 1 || weekday(date) == 7 }
        func weight(_ date: Date) -> Double { isWeekend(date) ? weekendWeight : weekdayWeight }
        // 剩余天数（第 k..<7 天）的权重和；权重恒正
        func remainingWeight(_ k: Int) -> Double {
            (k..<7).reduce(0) { sum, j in
                guard let d = calendar.date(byAdding: .day, value: j, to: first) else { return sum }
                return sum + weight(d)
            }
        }

        // 每日实际：首日组用减法推导；其余各组完整落在周期内，直接取接口自然日值。
        // 中间任一日缺失 = 数据缺口 → 首日无法精确推导，宁可缺口不造数。
        var actuals = [Double?](repeating: nil, count: 7)
        var sumAfterFirst = 0.0
        var othersValid = true
        for k in 1..<7 {
            guard let day = calendar.date(byAdding: .day, value: k, to: first) else { return nil }
            guard day <= today else { continue }   // 未来日：无实际值
            guard let value = daily?[keyFormatter.string(from: day)] else { othersValid = false; continue }
            actuals[k] = value
            sumAfterFirst += value
        }
        if othersValid {
            let derived = used - sumAfterFirst
            actuals[0] = derived >= 0 ? derived : nil   // 负值 = 口径漂移，按缺口处理
        }

        // 动态预设分两段：
        // - 已过天（含今天）= 递推历史值——当天开始时把「当时剩余」按当日之后的剩余权重
        //   归一化，即「那天早上看到的预算」，用于与当天实际对比；
        // - 未来天 = 快照值——当前剩余按「严格未来日的权重」一次性按预设比例分给每个未
        //   过日：同星期几等高、不逐日攀升、末柱不独吞剩余；今天未用完的份额回流未来，
        //   故省 → 高于预设、超 → 低于预设、踩线 → 等于预设，未来柱之和恒等于当前剩余。
        // 已过日缺实际值 → 其后及未来的动态均不可信（nil），不造数。
        var dates: [Date] = []
        dates.reserveCapacity(7)
        for k in 0..<7 {
            guard let day = calendar.date(byAdding: .day, value: k, to: first) else { return nil }
            dates.append(day)
        }
        var dynamics = [Double?](repeating: nil, count: 7)
        var remaining = limit
        var subsequentBroken = false
        var todayIndex = -1
        for k in 0..<7 {
            let day = dates[k]
            guard day <= today else { continue }   // 未来天在快照阶段统一计算
            todayIndex = k
            if !subsequentBroken {
                dynamics[k] = remaining * weight(day) / remainingWeight(k)
            }
            if let actual = actuals[k] {
                remaining = max(0, remaining - actual)
            } else {
                subsequentBroken = true
            }
        }
        if todayIndex >= 0, !subsequentBroken {
            // 快照分母只含严格未来日：今天没用完的份额自动回流给未来几天——
            // 已用 <（含今天的）预设总量 → 未来柱高于预设（省→上调）；超过 → 低于预设（超→下调）；
            // 恰好踩线 → 等于预设。未来柱之和恒等于当前剩余，总量与官方对账不破。
            let snapshotWeight = remainingWeight(todayIndex + 1)
            for k in (todayIndex + 1)..<7 {
                dynamics[k] = remaining * weight(dates[k]) / snapshotWeight
            }
        }
        var days: [GLMCycleDay] = []
        days.reserveCapacity(7)
        for k in 0..<7 {
            let day = dates[k]
            days.append(GLMCycleDay(date: day, isWeekend: isWeekend(day), weight: weight(day),
                                    preset: limit * weight(day), actual: actuals[k], dynamic: dynamics[k]))
        }
        return GLMCycleBudget(days: days, limit: limit, used: used, reset: reset)
    }

    /// 周期剩余额度（quota 权威口径）
    var remaining: Double { max(0, limit - used) }
    /// 今天之后的剩余天数（不含今天；今天之后无剩余日时为 0）
    func futureDayCount(now: Date, calendar: Calendar = .current) -> Int {
        let today = calendar.startOfDay(for: now)
        return days.filter { $0.date > today }.count
    }
}

enum GLMNumber {
    static func finite(_ value: Any?) -> Double? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let number = Double(trimmed), number.isFinite else { return nil }
            return number
        }
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let result = number.doubleValue
        return result.isFinite ? result : nil
    }

    static func integer(_ value: Any?) -> Int? {
        guard let number = finite(value), number.rounded(.towardZero) == number,
              number >= Double(Int.min), number < Double(Int.max) else { return nil }
        return Int(number)
    }

    static func nonnegativeRoundedInteger(_ value: Any?) -> Int? {
        guard let number = finite(value), number >= 0 else { return nil }
        return Int(exactly: number.rounded())
    }
}

enum GLMFreshness {
    static func isStale(lastSuccess: Date?, hasData: Bool, now: Date, after: TimeInterval) -> Bool {
        guard hasData else { return false }
        guard let lastSuccess = lastSuccess else { return true }
        return now.timeIntervalSince(lastSuccess) > after
    }

    static func availableCards(_ cards: [Date], now: Date) -> [Date] {
        cards.filter { $0 > now }.sorted()
    }

    /// 纯函数：fresh 成功 → 新值+新成功时间+清错误；仅失败 → 保留旧值/旧成功时间+记录错误；
    /// 两者皆无 → 原样返回。调用处对结果做顺序赋值——不要把 self 的多个子字段同时作为
    /// inout 实参传入一个调用（同一存储属性的并发独占访问会触发 Swift 运行时崩溃）。
    static func apply<T>(fresh: T?, failure: String?, old: T?, oldLastOK: Date?, oldError: String?,
                         now: Date) -> (value: T?, lastOK: Date?, error: String?) {
        if let fresh = fresh {
            return (fresh, now, nil)
        }
        if let failure = failure {
            return (old, oldLastOK, failure)
        }
        return (old, oldLastOK, oldError)
    }
}

enum GLMSubscriptionFreshness {
    static func apply(fresh: SubscriptionInfo?, succeeded: Bool, failure: String?, old: SubscriptionInfo?,
                      oldLastOK: Date?, oldError: String?, now: Date) -> (SubscriptionInfo?, Date?, String?) {
        if succeeded { return (fresh, now, nil) }
        if let failure = failure { return (old, oldLastOK, failure) }
        return (old, oldLastOK, oldError)
    }
}

enum GLMRefreshDispatch {
    static func start(slowDue: Bool, quota: () -> Void, slow: () -> Void) {
        quota()
        if slowDue { slow() }
    }
}

enum GLMRefreshSchedule {
    static func slowItemsDue(cycle: Int, every: Int = 5, manual: Bool) -> Bool {
        manual || (every > 0 && cycle % every == 0)
    }
}

struct ResetCardsResult {
    var fiveHour: [Date]?
    var week: [Date]?
    var fiveHourError: String?
    var weekError: String?
}

/// Each network callback serializes its merge through this accumulator before leaving the group.
final class RefreshAccumulator {
    private let lock = NSLock()
    private var value = UsageData()

    func update(_ body: (inout UsageData) -> Void) {
        lock.lock(); defer { lock.unlock() }
        body(&value)
    }

    func snapshot() -> UsageData {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

final class RefreshGate {
    private let lock = NSLock()
    private var active = false
    private var queuedManual = false

    func begin(manual: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !active else { if manual { queuedManual = true }; return false }
        active = true
        return true
    }

    /// Returns true when one queued manual full refresh should start; in that case the gate stays held.
    func finish() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if queuedManual { queuedManual = false; return true }
        active = false
        return false
    }
}

enum GLMConnectionRecovery {
    enum Action { case none, unlock, settings }
    static func action(quotaError: String?, resetError: String?) -> Action {
        if quotaError == CredStore.keychainUnavailableMessage || quotaError == CredStore.v2LockedMessage
            || resetError == CredStore.v2LockedMessage { return .unlock }
        if let error = quotaError, [CredStore.newCredentialMessage, CredStore.missingPlanMessage,
                                  "HTTP 401", "HTTP 403"].contains(error) { return .settings }
        return .none
    }
}

enum GLMPlanConnection {
    enum Outcome { case invalid, saveFailed, connected }
    static func commit(_ result: UsageData, key: String, save: (String) -> Bool) -> Outcome {
        guard result.quotaError == nil, result.fiveHour != nil, result.week != nil else { return .invalid }
        return save(key) ? .connected : .saveFailed
    }
}

// MARK: - 网络请求（智谱开放平台监控接口）
//
// 三个接口均来自官方 glm-plan-usage 插件（zai-org/zai-coding-plugins）：
//   GET {base}/api/monitor/usage/quota/limit                    额度窗口（无参数）
//   GET {base}/api/monitor/usage/model-usage?startTime=&endTime= 按小时 token/调用数
//   GET {base}/api/monitor/usage/tool-usage?startTime=&endTime=  MCP 工具次数
// 时间参数为本地时区 "yyyy-MM-dd HH:mm:ss"；面板连接使用官方接口约定的原始 API Key，旧凭据沿用 Bearer。
// token 统计由服务端完成，无需扫描本地会话日志（与 KimiUsage 的差异点）。
// 另有两个扩展接口：
//   GET https://zcode.z.ai/api/v1/coding-plan/reset/status  重置卡（额度重置卡），
//       需 Authorization/X-Bigmodel-Authorization/Bigmodel-Target-Type 三个自定义头，成功码 code==0
//   GET {base}/api/monitor/credit-usage/activity?type=1      每日 credits（本周期额度分配图）
//   GET {base}/api/biz/subscription/list                    套餐订阅（code==200，data 为数组）

enum Fetcher {
    static let base = "https://open.bigmodel.cn"

    // 专用 ephemeral 会话：不写磁盘缓存/Cookie，并统一请求与资源超时。
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        return URLSession(configuration: config)
    }()

    private static let validDateRegex = try? NSRegularExpression(pattern: #"\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}"#)

    static func authRequest(_ url: URL, apiKey: String, rawKey: Bool = false) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(rawKey ? apiKey : "Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("GlmUsage-Menubar/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return req
    }

    static func authRequest(_ urlStr: String, apiKey: String, rawKey: Bool = false) -> URLRequest? {
        guard let url = URL(string: urlStr) else { return nil }
        return authRequest(url, apiKey: apiKey, rawKey: rawKey)
    }

    private static func winParams(from: Date, to: Date) -> [URLQueryItem] {
        let f = Fmt.queryTime
        return [URLQueryItem(name: "startTime", value: f.string(from: from)),
                URLQueryItem(name: "endTime", value: f.string(from: to))]
    }

    /// 通用 GET（code==200 判成功），回调 data 字段原始 JSON（dict / array 均可）
    private static func fetchRaw(apiKey: String, path: String, from: Date? = nil, to: Date? = nil, rawKey: Bool = false,
                                 extraQuery: [URLQueryItem] = [], completion: @escaping (Any?, String?) -> Void) {
        // host 按凭据键族选（zai_cn OAuth → api.z.ai）；zai 平台认证用裸 token（官方插件口径）
        let host = CredStore.monitorHost()
        let useRawKey = rawKey || host == CredStore.zaiMonitorHost
        let req: URLRequest?
        if let from = from, let to = to {
            var comp = URLComponents(string: host + path)
            comp?.queryItems = winParams(from: from, to: to) + extraQuery
            req = comp?.url.flatMap { authRequest($0, apiKey: apiKey, rawKey: useRawKey) }
        } else {
            req = authRequest(host + path, apiKey: apiKey, rawKey: useRawKey)
        }
        guard let req = req else { completion(nil, "bad url"); return }
        session.dataTask(with: req) { data, resp, err in
            // 先看 HTTP 状态：非 200 且 body 非 JSON 时也能报出真实状态码，而不是笼统的 bad response
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                completion(nil, "HTTP \(http.statusCode)"); return
            }
            guard err == nil, let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(nil, err?.localizedDescription ?? "bad response"); return
            }
            guard let code = GLMNumber.integer(obj["code"]), code == 200 else {
                let code = GLMNumber.integer(obj["code"]).map(String.init) ?? "missing or invalid"
                completion(nil, "code \(code)"); return
            }
            completion(obj["data"], nil)
        }.resume()
    }

    /// data 为 dict 的接口走这里（额度窗口 / token 统计 / MCP 工具 / 每日 credits）
    static func fetch(apiKey: String, path: String, from: Date? = nil, to: Date? = nil, rawKey: Bool = false,
                      extraQuery: [URLQueryItem] = [], completion: @escaping ([String: Any]?, String?) -> Void) {
        fetchRaw(apiKey: apiKey, path: path, from: from, to: to, rawKey: rawKey, extraQuery: extraQuery) { data, err in
            completion(data as? [String: Any], err)
        }
    }

    /// 额度窗口：5 小时 + 7 天（周）
    static func fetchQuota(apiKey: String, rawKey: Bool = false, completion: @escaping (UsageData) -> Void) {
        fetch(apiKey: apiKey, path: "/api/monitor/usage/quota/limit", rawKey: rawKey) { data, err in
            completion(parseQuota(data, error: err, now: Date()))
        }
    }

    /// Each quota window is validated independently; an invalid window never becomes a zero value.
    static func parseQuota(_ data: [String: Any]?, error: String?, now: Date) -> UsageData {
        var result = UsageData()
        if let error = error {
            result.fiveHourError = error
            result.weekError = error
            result.quotaError = error
            return result
        }
        guard let data = data else {
            result.fiveHourError = "no quota data"
            result.weekError = "no quota data"
            result.quotaError = "no quota data"
            return result
        }
        result.level = data["level"] as? String
        guard let limits = data["limits"] as? [[String: Any]] else {
            result.fiveHourError = "missing or invalid limits"
            result.weekError = "missing or invalid limits"
            result.quotaError = "missing or invalid limits"
            return result
        }

        var sawFive = false
        var sawWeek = false
        for row in limits {
            let type = row["type"] as? String ?? ""
            let unit = GLMNumber.integer(row["unit"])
            let number = GLMNumber.integer(row["number"])
            var isFive = false
            var isWeek = false
            if type == "TOKENS_LIMIT" { isFive = true }
            else if type == "TIME_LIMIT" { isWeek = true }
            else if type == "CREDIT_LIMIT" {
                if unit == 3 { isFive = true }
                else if unit == 6 { isWeek = true }
            }
            guard isFive || isWeek else { continue }
            if isFive { sawFive = true }
            if isWeek { sawWeek = true }

            let label = isFive ? "5 小时窗口" : "7 天额度"
            let window = isFive ? "5H" : "7D"
            let invalid = "invalid \(window) quota fields"
            // number 语义按 unit 不同：5 小时窗实测 number==5（小时数），必须校验；
            // 周窗（unit 6）实测返回 number==1（2026-11-04 实际接口脱敏样例，与官方文档「7 天」
            // 不一致），不能照搬 number==7 校验，否则会把真实周窗响应全部拒绝
            if type == "CREDIT_LIMIT" && (unit == nil || (isFive && number != 5)) {
                if isFive { result.fiveHourError = invalid } else { result.weekError = invalid }
                continue
            }
            // 超额时 currentValue 可大于 usage，仍保留窗口。
            let fields = ["usage", "currentValue", "remaining", "percentage"]
            let bad = fields.filter { GLMNumber.finite(row[$0]) == nil }
            guard bad.isEmpty, let limit = GLMNumber.finite(row["usage"]), limit > 0,
                  let used = GLMNumber.finite(row["currentValue"]), used >= 0,
                  let remaining = GLMNumber.finite(row["remaining"]), remaining >= 0, remaining <= limit,
                  GLMNumber.nonnegativeRoundedInteger(limit) != nil,
                  GLMNumber.nonnegativeRoundedInteger(used) != nil,
                  GLMNumber.nonnegativeRoundedInteger(remaining) != nil,
                  let percentage = GLMNumber.finite(row["percentage"]), (0...100).contains(percentage) else {
                var invalidFields = bad
                if let n = GLMNumber.finite(row["usage"]), n <= 0 || GLMNumber.nonnegativeRoundedInteger(n) == nil { invalidFields.append("usage") }
                if let n = GLMNumber.finite(row["currentValue"]), n < 0 || GLMNumber.nonnegativeRoundedInteger(n) == nil { invalidFields.append("currentValue") }
                if let n = GLMNumber.finite(row["remaining"]), n < 0 || n > (GLMNumber.finite(row["usage"]) ?? 0) || GLMNumber.nonnegativeRoundedInteger(n) == nil { invalidFields.append("remaining") }
                if let n = GLMNumber.finite(row["percentage"]), !(0...100).contains(n) { invalidFields.append("percentage") }
                let detail = invalidFields.joined(separator: ", ")
                if isFive { result.fiveHourError = "invalid \(window): \(detail)" } else { result.weekError = "invalid \(window): \(detail)" }
                continue
            }
            // 服务端的 currentValue / remaining 分别取整，percentage 也会截断或向上取整。
            // 按余额计算进度，允许 1 个百分点的取整差异；明显矛盾仍提示警告。
            var warnings: [String] = []
            let usedRatio = (limit - remaining) / limit
            if abs((min(used, limit) + remaining) - limit) > max(1.5, limit * 0.000001)
                || abs(percentage - usedRatio * 100) > 1.000001 {
                warnings.append("invalid \(window): inconsistent usage/currentValue/remaining/percentage")
            }
            let reset: Date?
            if let rawReset = row["nextResetTime"] {
                if let milliseconds = GLMNumber.finite(rawReset), milliseconds > 0 {
                    reset = Date(timeIntervalSince1970: milliseconds / 1000)
                } else { reset = nil; warnings.append("invalid \(window): nextResetTime") }
            } else { reset = nil }
            let entry = LimitEntry(label: label, isFiveHour: isFive, limit: limit, used: used,
                                   remaining: remaining, usedRatio: usedRatio, reset: reset)
            let warning = warnings.isEmpty ? nil : warnings.joined(separator: "; ")
            if isFive, result.fiveHour == nil {
                result.fiveHour = entry
                result.fiveHourWarning = warning
            }
            if isWeek, result.week == nil {
                result.week = entry
                result.weekWarning = warning
            }
        }
        if result.fiveHour == nil && !sawFive { result.fiveHourError = "missing 5H quota" }
        if result.week == nil && !sawWeek { result.weekError = "missing 7D quota" }
        if result.fiveHour == nil && result.week == nil {
            result.quotaError = [result.fiveHourError, result.weekError].compactMap { $0 }.joined(separator: "; ")
        }
        return result
    }

    /// model-usage：一个时间窗的 token/调用统计；第二/三参数为每日桶与其解析失败标记
    /// （复用同一响应，不新增请求；Gate 已于 2026-11-06 真实验收确认，解析失败仍整体拒绝）
    static func fetchModelUsage(apiKey: String, from: Date, to: Date, includeLocal: Bool = true, rawKey: Bool = false,
                                parseDaily: Bool = true,
                                preloadedLocal: (() -> GLMStartPlanUsage.Snapshot?)? = nil,
                                completion: @escaping (ModelUsage?, [GLMDayBucket]?, Bool, String?) -> Void) {
        // 环境变量可指向其他账号，其用量不能与当前 ZCode 的本机记录直接合并。
        let externalKey = ProcessInfo.processInfo.environment[CredStore.envKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        fetch(apiKey: apiKey, path: "/api/monitor/usage/model-usage", from: from, to: to, rawKey: rawKey) { data, err in
            guard let data = data, err == nil else { completion(nil, nil, false, err ?? "no data"); return }
            guard let usage = parseModelUsage(data) else {
                completion(nil, nil, false, "missing or invalid model usage fields"); return
            }
            let daily: (buckets: [GLMDayBucket]?, parseFailed: Bool) = parseDaily
                ? Self.dailyBuckets(from: data, windowStart: from, now: Date())
                : (nil, false)
            guard includeLocal && externalKey?.isEmpty != false else {
                completion(usage, daily.buckets, daily.parseFailed, nil)
                return
            }
            let startPlan: GLMStartPlanUsage.Snapshot?
            if let preloadedLocal {
                startPlan = preloadedLocal()
            } else {
                startPlan = try? GLMStartPlanUsage.load(from: from, to: to)
            }
            guard let startPlan else {
                // 本地赠送用量库读失败（如 ZCode 正活跃写入、busy 超时）：服务端统计本身有效，
                // 降级为未合并的服务端数据继续展示，不再整体丢弃本次成功响应回退旧值。
                completion(usage, daily.buckets, daily.parseFailed, nil)
                return
            }
            completion(startPlan.merging(usage, from: from, to: to),
                       parseDaily ? daily.buckets.map { startPlan.merging($0) } : nil,
                       daily.parseFailed, nil)
        }
    }

    /// 同一响应 → 每日桶。三分语义：
    /// - buckets 非 nil：解析/聚合成功；
    /// - buckets nil + parseFailed=false：Gate 关闭时的正常空态「暂不可用」
    ///   （Gate 已于 2026-11-06 验收开启，此分支当前不可达，保留作 Gate 翻转时的语义文档）；
    /// - buckets nil + parseFailed=true：响应无字段/解析失败 → 上层按失败保留旧值并给简短「待更新」，
    ///   不得静默拿旧图冒充新数据，也不显示技术细节。
    static func dailyBuckets(from data: [String: Any], windowStart: Date, now: Date) -> (buckets: [GLMDayBucket]?, parseFailed: Bool) {
        guard GLMDailyUsage.productionGateConfirmed else { return (nil, false) }
        guard let timeline = GLMDailyUsage.parseTimeline(data),
              let buckets = GLMDailyUsage.frame(from: timeline, now: now, coverageStart: windowStart) else {
            return (nil, true)
        }
        return (buckets, false)
    }

    static func parseModelUsage(_ data: [String: Any]) -> ModelUsage? {
        guard let total = data["totalUsage"] as? [String: Any],
              let tokens = GLMNumber.integer(total["totalTokensUsage"]), tokens >= 0,
              let calls = GLMNumber.integer(total["totalModelCallCount"]), calls >= 0 else { return nil }
        var byModel: [(String, Double)] = []
        if let rawList = data["modelSummaryList"] {
            guard let list = rawList as? [[String: Any]] else { return nil }
            var seen = Set<String>()
            for model in list {
                guard let count = GLMNumber.integer(model["totalTokens"]), count >= 0 else { return nil }
                let name = model["modelName"] as? String ?? "?"
                // 重名模型行 = 协议异常：与 parseTimeline 同口径整体拒绝，避免明细重复展示/双计观感
                guard !seen.contains(name) else { return nil }
                seen.insert(name)
                byModel.append((name, Double(count)))
            }
        }
        return ModelUsage(totalTokens: Double(tokens), totalCalls: Double(calls), byModel: byModel)
    }

    /// 每日 credits（本周期额度分配图数据源）：GET /api/monitor/credit-usage/activity?type=1
    /// 验收口径（2026-11-12，本机 ZCode 凭证 Bearer）：code==200，data.timezone 固定
    /// "Asia/Shanghai"，data.series 按自然日给出 totalCredits（字符串小数）+ date，
    /// 请求范围内无缺口、未发生日明确为 0。与既有监控接口同域名同认证，无新增请求头。
    static func fetchDailyCredits(apiKey: String, from: Date, to: Date, rawKey: Bool = false,
                                  completion: @escaping ([String: Double]?, String?) -> Void) {
        fetch(apiKey: apiKey, path: "/api/monitor/credit-usage/activity", from: from, to: to, rawKey: rawKey,
              extraQuery: [URLQueryItem(name: "type", value: "1")]) { data, err in
            guard let data = data, err == nil else { completion(nil, err ?? "no data"); return }
            guard let series = parseDailyCredits(data) else {
                completion(nil, "missing or invalid daily credits fields"); return
            }
            completion(series, nil)
        }
    }

    /// credit-usage/activity data → ["yyyy-MM-dd": credits]。任一异常整体拒绝：
    /// timezone 缺失或不符、series 缺失/为空、date 非规定格式（round-trip 校验）、
    /// totalCredits 缺失/非法/负值、日期重复——未知日不得当 0，由上层按缺口降级。
    static func parseDailyCredits(_ data: [String: Any]) -> [String: Double]? {
        // 日界口径固定 Asia/Shanghai（与本地自然日一致的目标场景）；漂移说明口径变了，整体拒绝
        guard let timezone = data["timezone"] as? String, timezone == "Asia/Shanghai" else { return nil }
        guard let rows = data["series"] as? [[String: Any]], !rows.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        var result: [String: Double] = [:]
        for row in rows {
            guard let text = row["date"] as? String,
                  let date = formatter.date(from: text), formatter.string(from: date) == text else { return nil }
            guard let credits = GLMNumber.finite(row["totalCredits"]), credits >= 0, credits.isFinite else { return nil }
            guard result[text] == nil else { return nil }   // 日期重复 = 协议异常（可能双计）
            result[text] = credits
        }
        return result
    }

    /// tool-usage：MCP 工具次数（网络搜索 / 网页读取）
    static func fetchToolUsage(apiKey: String, from: Date, to: Date, rawKey: Bool = false,
                               completion: @escaping (ToolUsage?, String?) -> Void) {
        fetch(apiKey: apiKey, path: "/api/monitor/usage/tool-usage", from: from, to: to, rawKey: rawKey) { data, err in
            guard let data = data, err == nil else { completion(nil, err ?? "no data"); return }
            guard let usage = parseToolUsage(data) else {
                completion(nil, "missing or invalid tool usage fields"); return
            }
            completion(usage, nil)
        }
    }

    static func parseToolUsage(_ data: [String: Any]) -> ToolUsage? {
        guard let total = data["totalUsage"] as? [String: Any],
              let search = GLMNumber.integer(total["totalNetworkSearchCount"]), search >= 0,
              let webRead = GLMNumber.integer(total["totalWebReadMcpCount"]), webRead >= 0 else { return nil }
        return ToolUsage(networkSearch: Double(search), webRead: Double(webRead))
    }

    // 重置卡（额度重置卡）：ZCode 侧接口，成功码为 code==0（与 open.bigmodel.cn 系的 200 不同）
    static let resetBase = "https://zcode.z.ai"

    /// 重置卡接口统一请求构造（GET status / POST use 共用同一套双 token 认证头）
    private static func resetRequest(_ path: String, jwt: String, maas: String,
                                     method: String = "GET", body: [String: Any]? = nil) -> URLRequest? {
        guard let url = URL(string: resetBase + path) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = method
        // zcodejwttoken 明文可能已自带 "Bearer " 前缀，避免重复拼接
        let auth = jwt.lowercased().hasPrefix("bearer ") ? jwt : "Bearer \(jwt)"
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        req.setValue(maas, forHTTPHeaderField: "X-Bigmodel-Authorization")
        req.setValue("PERSONAL", forHTTPHeaderField: "Bigmodel-Target-Type")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("GlmUsage-Menubar/1.0", forHTTPHeaderField: "User-Agent")
        if let body { req.httpBody = try? JSONSerialization.data(withJSONObject: body) }
        return req
    }

    /// 查询可用重置卡列表；jwt/maas 为 ZCode 登录态 token，过期/缺失由上层优雅降级
    static func fetchResetCards(jwt: String, maas: String,
                                completion: @escaping (ResetCardsResult) -> Void) {
        guard let req = resetRequest("/api/v1/coding-plan/reset/status", jwt: jwt, maas: maas) else {
            completion(ResetCardsResult(fiveHourError: "bad url", weekError: "bad url")); return
        }
        session.dataTask(with: req) { data, resp, err in
            guard err == nil, let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                let error = err?.localizedDescription ?? "bad response"
                completion(ResetCardsResult(fiveHourError: error, weekError: error)); return
            }
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                let error = "HTTP \(http.statusCode)"
                completion(ResetCardsResult(fiveHourError: error, weekError: error)); return
            }
            let code = GLMNumber.integer(obj["code"]) ?? -1
            guard code == 0 else {
                let error = "code \(code) \(obj["msg"] as? String ?? "")"
                completion(ResetCardsResult(fiveHourError: error, weekError: error)); return
            }
            guard let d = obj["data"] as? [String: Any] else {
                completion(ResetCardsResult(fiveHourError: "no data", weekError: "no data")); return
            }
            completion(parseResetCards(d, now: Date()))
        }.resume()
    }

    static func parseResetCards(_ data: [String: Any], now: Date) -> ResetCardsResult {
        func cards(_ key: String) -> ([Date]?, String?) {
            guard let raw = data[key] else { return (nil, "missing \(key)") }
            guard let list = raw as? [[String: Any]] else { return (nil, "invalid \(key)") }
            var dates: [Date] = []
            for card in list {
                guard let millis = GLMNumber.finite(card["expire_at"]), millis > 0 else {
                    return (nil, "invalid \(key) expiration")
                }
                let date = Date(timeIntervalSince1970: millis / 1000)
                if date > now { dates.append(date) }
            }
            return (dates.sorted(), nil)
        }
        let five = cards("available_five_hour_resets")
        let week = cards("available_week_resets")
        return ResetCardsResult(fiveHour: five.0, week: week.0,
                                fiveHourError: five.1, weekError: week.1)
    }

    /// 使用一张重置卡（写操作；仅由用户在界面上确认后调用，绝不自动触发）
    /// idempotencyKey 由调用方生成并在结果未知时保留复用——服务器按 key 幂等，重试不会重复扣卡
    static func useResetCard(jwt: String, maas: String, resetType: ResetCardType,
                             idempotencyKey: String,
                             completion: @escaping (ResetUseOutcome) -> Void) {
        let trimmed = idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64,
              let req = resetRequest("/api/v1/coding-plan/reset/use", jwt: jwt, maas: maas,
                                     method: "POST",
                                     body: ["idempotency_key": trimmed,
                                            "reset_type": resetType.rawValue]) else {
            completion(ResetUseOutcome(used: false, error: "bad request", retryable: false)); return
        }
        session.dataTask(with: req) { data, resp, err in
            if let err = err {
                completion(ResetUseOutcome(used: false, error: err.localizedDescription, retryable: true)); return
            }
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(ResetUseOutcome(used: false, error: "bad response", retryable: true)); return
            }
            completion(parseResetUseResponse(obj, httpStatus: (resp as? HTTPURLResponse)?.statusCode))
        }.resume()
    }

    /// 纯解析：成功 = code==0 且 data.used==true；服务端明确拒绝不可重试，
    /// 网络/5xx/code==0 但缺 used==true 均视为结果未知、可安全重试（复用同一幂等 key）
    static func parseResetUseResponse(_ obj: [String: Any], httpStatus: Int?) -> ResetUseOutcome {
        if let http = httpStatus, http != 200 {
            return ResetUseOutcome(used: false, error: "HTTP \(http)", retryable: http >= 500)
        }
        let code = GLMNumber.integer(obj["code"]) ?? -1
        guard code == 0 else {
            let msg = (obj["msg"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            return ResetUseOutcome(used: false, error: "code \(code)\(msg.isEmpty ? "" : " \(msg)")",
                                   retryable: false)
        }
        guard let d = obj["data"] as? [String: Any] else {
            return ResetUseOutcome(used: false, error: "no data", retryable: true)
        }
        if (d["used"] as? Bool) == true {
            return ResetUseOutcome(used: true, error: nil, retryable: false)
        }
        // code==0 但服务端未确认 used==true：消费状态未知，必须保留幂等 key（协议异常 ≠ 明确拒绝）
        return ResetUseOutcome(used: false, error: "服务器未确认使用结果", retryable: true)
    }

    /// 套餐订阅：取 status=="VALID" 的第一条；到期时间解析失败时仅降级显示名称
    /// 注：现行沿用默认 Bearer 认证头（未透传 rawKey），待实网确认后再决定是否透传。
    static func fetchSubscription(apiKey: String,
                                  completion: @escaping (SubscriptionInfo?, String?) -> Void) {
        fetchRaw(apiKey: apiKey, path: "/api/biz/subscription/list") { data, err in
            if let err = err { completion(nil, err); return }
            let result = parseSubscription(data)
            completion(result.0, result.1)
        }
    }

    static func parseSubscription(_ data: Any?) -> (SubscriptionInfo?, String?) {
        guard let list = data as? [[String: Any]] else { return (nil, "unexpected payload") }
        guard list.allSatisfy({ $0["status"] is String }) else { return (nil, "invalid subscription status") }
        let now = Date()
        let valid = list.filter { row in
            guard (row["status"] as? String)?.uppercased() == "VALID" else { return false }
            let dates = parseValidDates(row["valid"] as? String ?? "")
            // inCurrentPeriod 表明 valid 可能描述后续周期，不可用其起点排除当前订阅。
            if let current = row["inCurrentPeriod"] as? NSNumber, current.intValue == 0 { return false }
            if (row["inCurrentPeriod"] as? NSNumber)?.intValue != 1, dates.count >= 2, dates[0] > now { return false }
            if let expiry = parseSubscriptionExpiry(row), expiry < now { return false }
            return true
        }
        guard !valid.isEmpty else { return (nil, nil) }
        let current = valid.filter { ($0["inCurrentPeriod"] as? NSNumber)?.intValue == 1 }
        let candidates = current.isEmpty ? valid : current
        let ranked = candidates.map { row -> ([String: Any], Date?) in
            let dates = parseValidDates(row["valid"] as? String ?? "")
            return (row, dates.first)
        }.sorted { ($0.1 ?? .distantPast) > ($1.1 ?? .distantPast) }
        if ranked.count > 1 && (ranked[0].1 == nil || ranked[0].1 == ranked[1].1) {
            return (nil, "ambiguous active subscriptions")
        }
        let sub = ranked[0].0
        guard let name = sub["productName"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, "invalid subscription name")
        }
        return (SubscriptionInfo(name: name, expireDate: parseSubscriptionExpiry(sub)), nil)
    }

    /// valid 形如 "2026-09-26 18:18:52-2027-09-26 10:00:00"，但部分套餐返回的是
    /// 后续周期区间，不能直接总取末端。nextRenewTime 才是当前周期边界：若它与
    /// valid 中某一天一致，取该天对应的完整时间（保留接口给出的时分秒）；否则
    /// 直接取 nextRenewTime。旧响应没有 nextRenewTime 时才回退到 valid 末端。
    private static func parseSubscriptionExpiry(_ sub: [String: Any]) -> Date? {
        let valid = sub["valid"] as? String ?? ""
        let dates = parseValidDates(valid)
        if let next = sub["nextRenewTime"] as? String, next.count >= 10 {
            let day = String(next.prefix(10))
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd"
            if let nextDay = f.date(from: day) {
                if let match = dates.first(where: { Calendar.current.isDate($0, inSameDayAs: nextDay) }) {
                    return match
                }
                return nextDay
            }
        }
        return dates.last
    }

    private static func parseValidDates(_ valid: String) -> [Date] {
        guard let re = validDateRegex else {
            return []
        }
        let ns = valid as NSString
        return re.matches(in: valid, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            let s = ns.substring(with: m.range).replacingOccurrences(of: " ", with: "T")
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"   // 无时区字段，按本地时区解释
            return f.date(from: s)
        }
    }
}

// MARK: - 菜单栏堆叠两行文字渲染

enum StackImage {
    struct Line: Equatable {
        let badge: String
        let label: String
        let value: String
        let remaining: Double?
    }

    // 纯几何：badge（峰谷/过期 emoji）挂在文本列左侧向左突出，两行正文从同一 x 起左对齐（5H/7D 对齐）；
    // todayBar=true 时文本列右侧追加今日用量单柱区（实心柱 + 预设虚线刻度）
    static func geometry(badge1Width: CGFloat, badge2Width: CGFloat,
                         text1Width: CGFloat, text2Width: CGFloat, todayBar: Bool = false)
            -> (textX: CGFloat, badge1X: CGFloat?, badge2X: CGFloat?, barsX: CGFloat?, width: CGFloat) {
        let margin: CGFloat = 1
        let gap: CGFloat = 2
        let hasBadge = badge1Width > 0 || badge2Width > 0
        let textX = margin + (hasBadge ? ceil(max(badge1Width, badge2Width)) + gap : 0)
        let badge1X = badge1Width > 0 ? textX - gap - ceil(badge1Width) : nil
        let badge2X = badge2Width > 0 ? textX - gap - ceil(badge2Width) : nil
        var width = textX + ceil(max(text1Width, text2Width)) + margin
        let barsX = todayBar ? width - margin + TodayBar.leadingGap : nil
        if todayBar { width += TodayBar.blockWidth }
        return (textX, badge1X, badge2X, barsX, width)
    }

    /// 今日用量迷你单柱（菜单栏文字右侧；数据源与面板周期分配图一致）：
    /// 1pt 细实线框 = 今日预设量（框高即 100% 预设，上下与两行文字墨迹块齐平、宽与柱同宽）；
    /// 底部实心柱 = 实际/预设 映射到框高（≤70% 绿、>70% 橙、>90% 红），达预设即满框、
    /// 超预设柱高不变（满框红即超额信号）。横向虚线刻度与虚线轮廓两版实测后弃用
    /// （断续线在菜单栏尺度下可见度不足），连续细实线 + 围合满框更易辨识。
    struct TodayBar: Equatable {
        enum Tier { case normal, warn, critical }
        let ratio: Double       // 实际/预设
        var tier: Tier { ratio > 0.9 ? .critical : (ratio > 0.7 ? .warn : .normal) }
        var fill: NSColor {
            switch tier {
            case .critical: return .systemRed
            case .warn: return .systemOrange
            case .normal: return GLMPeakTint.accent
            }
        }
        static let presetHeight: CGFloat = 17     // 框高 = 预设 100%，外缘 y∈[3,20] 与文字主笔画带 py1..py17 严格同行
        static let maxActualHeight: CGFloat = 17   // 达预设满框封顶，超预设柱高不变
        static let barWidth: CGFloat = 4
        static let leadingGap: CGFloat = 3
        static var blockWidth: CGFloat { ceil(leadingGap + barWidth) }
        var actualHeight: CGFloat {
            max(2.5, min(Self.maxActualHeight, Self.presetHeight * CGFloat(ratio)))
        }
        init?(actual: Double, preset: Double) {
            guard preset > 0, actual >= 0, actual.isFinite else { return nil }
            self.init(ratio: actual / preset)
        }
        init(ratio: Double) {
            self.ratio = min(1.6, max(0, ratio))
        }
    }

    private static func attributed(_ line: Line, font: NSFont) -> NSAttributedString {
        let result = NSMutableAttributedString(string: line.label + " ", attributes: [
            .font: font,
            .foregroundColor: NSColor.labelColor
        ])
        result.append(NSAttributedString(string: line.value, attributes: [
            .font: font,
            .foregroundColor: GLMRemainingColor.color(line.remaining)
        ]))
        return result
    }

    static func make(line1: Line, line2: Line, todayBar: TodayBar? = nil, appearance: NSAppearance? = nil) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .semibold)
        let s1 = attributed(line1, font: font)
        let s2 = attributed(line2, font: font)
        let badgeAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        let b1 = line1.badge.isEmpty ? nil : NSAttributedString(string: line1.badge, attributes: badgeAttrs)
        let b2 = line2.badge.isEmpty ? nil : NSAttributedString(string: line2.badge, attributes: badgeAttrs)
        let g = geometry(badge1Width: b1?.size().width ?? 0, badge2Width: b2?.size().width ?? 0,
                         text1Width: s1.size().width, text2Width: s2.size().width, todayBar: todayBar != nil)
        let draw = {
            // badge1（峰谷 🔥/过期 ⚠️）挂在两行之间而非钉在 5H 行：emoji 墨迹高 12pt（文字仅 7pt），
            // 原先 y=10.5 会顶着画布上缘（墨迹 11..21）。y=5.5 墨迹带 ≈6..18，中心 12 与两行墨迹块
            // 中心（3.5..20.5 的中点）重合，底缘略高于 7D 行；⚠️ 单独出现时同样居中，语义由 toolTip/status.json 承载
            if let x = g.badge1X { b1?.draw(at: NSPoint(x: x, y: 5.5)) }
            if let x = g.badge2X { b2?.draw(at: NSPoint(x: x, y: 0.5)) }
            s1.draw(at: NSPoint(x: g.textX, y: 10.5))
            s2.draw(at: NSPoint(x: g.textX, y: 0.5))
            // 今日单柱：细实线框 = 今日预设量（框高 100% 预设）。逐像素实测文字主笔画带为
            // py1..py17（顶部坐标；底部坐标 y∈[3,20]），框外缘落在整像素行上——1pt 边在
            // @1x 为整行约 85% 强度、@2x 为 2px，顶/底边仍与文字同起止行；实心柱 = 实际/预设
            // 映射到框高（绿/橙/红），达预设满框封顶、超预设柱高不变（满框红即超额）。框线
            // 画在实心柱之上
            if let bar = todayBar, let x = g.barsX {
                let baseline: CGFloat = 3
                bar.fill.setFill()
                NSRect(x: x, y: baseline, width: TodayBar.barWidth, height: bar.actualHeight).fill()
                // 环形填充（even-odd 外矩形减内矩形）替代描边：0.875pt 描边在视网膜屏的
                // 角点对角物理像素只剩 ~14% 强度，实拍左上角成「缺口」（2026-11-12 确认）；
                // 填充的角点是实心方角，外缘仍精确等于柱宽与框高，边宽 1pt
                let ring = NSBezierPath()
                ring.appendRect(NSRect(x: x, y: baseline,
                                       width: TodayBar.barWidth, height: TodayBar.presetHeight))
                ring.appendRect(NSRect(x: x + 1, y: baseline + 1,
                                       width: TodayBar.barWidth - 2,
                                       height: TodayBar.presetHeight - 2))
                ring.windingRule = .evenOdd
                NSColor.labelColor.setFill()
                ring.fill()
            }
        }
        let img = NSImage(size: NSSize(width: ceil(g.width), height: 21), flipped: false) { _ in
            // 正常时不钉死绘制外观，由系统按每条菜单栏各自解析动态颜色，兼容双屏不同底色。
            // 显式外观仅供离线像素测试使用，生产渲染始终跟随菜单栏自身外观。
            if let appearance = appearance {
                appearance.performAsCurrentDrawingAppearance(draw)
            } else {
                draw()
            }
            return true
        }
        img.isTemplate = false   // 保留百分比余量颜色
        img.cacheMode = .never   // 小图直接重绘，避免菜单栏外观变化后复用旧颜色位图
        return img
    }
}

// MARK: - 格式化

enum Fmt {
    static func pct(_ v: Double?) -> String {
        guard let v = v else { return "--" }
        let p = v * 100
        if p > 0 && p < 1 { return "<1%" }
        return String(format: "%.0f%%", p)
    }
    static func pctLong(_ v: Double?) -> String {
        guard let v = v else { return "暂无数据" }
        return String(format: "%.2f%%", v * 100)
    }
    // 展示用 formatter 静态缓存：菜单每轮重建要调十几次，新建 DateFormatter 开销大
    private static func zhFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = format
        return f
    }
    private static let timeFmt = zhFormatter("HH:mm")
    private static let dayTimeFmt = zhFormatter("MM-dd HH:mm")
    private static let weekDayTimeFmt = zhFormatter("MM-dd E HH:mm")
    private static let expiresTodayFmt = zhFormatter("'今天' HH:mm")
    private static let expiresTomorrowFmt = zhFormatter("'明天' HH:mm")
    private static let expiresFullFmt = zhFormatter("yyyy-MM-dd HH:mm")
    private static let monthDayFmt = zhFormatter("M月d日")   // 每日用量选中日期
    private static let dayTickFmt = zhFormatter("M/d")       // 每日用量横轴刻度

    static func time(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return timeFmt.string(from: d)
    }
    // 最后成功时间的占位口径：无记录用 "--"（time() 对 nil 返回空串，不适合过期提示行）
    static func lastOK(_ d: Date?) -> String {
        guard let d = d else { return "--" }
        return time(d)
    }
    // 自诊断 JSON 用；仅主线程调用，static 单次构造避免每次刷新重复分配
    static let iso8601 = ISO8601DateFormatter()
    static func dayTime(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return dayTimeFmt.string(from: d)
    }
    // 额度窗口重置时间（5 小时/7 天统一格式）：带周几，如 "12-06 周六 13:46"
    static func weekDayTime(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return weekDayTimeFmt.string(from: d)
    }
    // 每日用量选中日期，如 "11月5日"
    static func monthDay(_ d: Date) -> String { monthDayFmt.string(from: d) }
    // 每日用量横轴刻度，如 "10/7"
    static func dayTick(_ d: Date) -> String { dayTickFmt.string(from: d) }
    // 重置卡/套餐到期提示：今天内 → "今天 HH:mm"；明天 → "明天 HH:mm"；否则完整日期（本地时区）
    static func expires(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return expiresTodayFmt.string(from: d) }
        if cal.isDateInTomorrow(d) { return expiresTomorrowFmt.string(from: d) }
        return expiresFullFmt.string(from: d)
    }
    // 自诊断 / --once 输出用完整日期时间（本地时区）
    static let fullTime: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()
    // 套餐到期输出用秒级完整时间（本地时区）
    static let fullSec: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
    // token 数量缩写：999 / 12.3K / 1.23M / 1.23B
    static func tokens(_ v: Double) -> String {
        if v >= 1_000_000_000 { return String(format: "%.2fB", v / 1_000_000_000) }
        if v >= 1_000_000 { return String(format: "%.2fM", v / 1_000_000) }
        if v >= 10_000 { return String(format: "%.1fK", v / 1_000) }
        if v >= 1_000 { return String(format: "%.2fK", v / 1_000) }
        return String(format: "%.0f", v)
    }
    static func credits(_ v: Double) -> String {
        guard v.isFinite, v >= 0, let n = Int(exactly: v.rounded()) else { return "超出范围" }
        return n.formatted(.number.grouping(.automatic))
    }
    // 输入量缩写（缓存命中卡，计划 UI 规格 "输入328M"/"输入2.5M"/"输入864K"）：
    // 3 位有效数字自适应 K/M/B 并去尾零；与 tokens() 的固定位数缩写并存，各有用途
    static func compactTokens(_ v: Double) -> String {
        guard v.isFinite, v >= 0 else { return "超出范围" }
        func scaled(_ unit: Double, suffix: String) -> String {
            let s = v / unit
            let decimals = s >= 100 ? 0 : (s >= 10 ? 1 : 2)
            var text = String(format: "%.\(decimals)f", s)
            if text.contains(".") {
                while text.hasSuffix("0") { text.removeLast() }
                if text.hasSuffix(".") { text.removeLast() }
            }
            return text + suffix
        }
        if v >= 1_000_000_000 { return scaled(1_000_000_000, suffix: "B") }
        if v >= 1_000_000 { return scaled(1_000_000, suffix: "M") }
        if v >= 1_000 { return scaled(1_000, suffix: "K") }
        return String(format: "%.0f", v)
    }
    static func count(_ v: Double) -> String {
        guard let n = GLMNumber.integer(v), n >= 0 else { return "超出范围" }
        return String(n)
    }
    static let queryTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"   // 本地时区，服务端按本地时间解释
        return f
    }()
}

// MARK: - 峰谷时段（新版积分制）
//
// 官方规则（docs.bigmodel.cn/cn/coding-plan/overview）：
//   高峰 = 周一~周五 14:00–18:00（北京时间 UTC+8），积分全价抵扣；
//   其余时间（含周末全天）= 非高峰，积分 5 折抵扣。
//   （老版 V1/V2 套餐的 3 倍/1 倍口径不适用于积分制账号）

enum Peak {
    static let tz = TimeZone(identifier: "Asia/Shanghai")!

    private static let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = tz
        return c
    }()

    /// 下一个高峰开始时刻（跳过周末）
    static func nextPeakStart(_ date: Date) -> Date {
        let today = cal.startOfDay(for: date)
        let h = cal.component(.hour, from: date)
        var day = today
        for _ in 0..<7 {
            let dc = cal.dateComponents([.weekday], from: day)
            if (2...6).contains(dc.weekday!), day > today || h < 14 {
                return cal.date(bySettingHour: 14, minute: 0, second: 0, of: day)!
            }
            day = cal.date(byAdding: .day, value: 1, to: day)!
        }
        return date
    }

    /// 高峰时刻判定（工作日 14:00–18:00）；evaluate 与面板 display 共用
    private static func isPeakMoment(_ c: DateComponents) -> Bool {
        (2...6).contains(c.weekday!) && c.hour! >= 14 && c.hour! < 18
    }

    /// 与峰谷判定同一时区（Asia/Shanghai）的「MM-dd HH:mm」：系统时区非 +8 时，
    /// 避免「今天 14:00」的判定与时刻文案用两套时区自相矛盾
    private static let dayTimeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "MM-dd HH:mm"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return f
    }()

    /// 目标时刻落在今天/明天时用相对表述，否则「MM-dd HH:mm」；文案口径与 evaluate 现有输出一致
    private static func relativeDayText(_ target: Date, time: String, at date: Date) -> String {
        if cal.isDate(target, inSameDayAs: date) { return "今天 \(time)" }
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: date), cal.isDate(target, inSameDayAs: tomorrow) {
            return "明天 \(time)"
        }
        return dayTimeFmt.string(from: target)
    }

    /// emoji：🔥 高峰 ＞ 无（普通非高峰不占宽度）
    static func evaluate(at date: Date = Date()) -> (emoji: String?, line: String) {
        let c = cal.dateComponents([.year, .month, .day, .hour, .weekday], from: date)
        let peak = isPeakMoment(c)

        let npText = relativeDayText(nextPeakStart(date), time: "14:00", at: date)

        let emoji = peak ? "🔥" : nil
        let line = peak
            ? "🔥 高峰期 · 积分全价（18:00 后恢复 5 折）"
            : "⚡ 非高峰 · 积分 5 折（下个高峰 \(npText)）"
        return (emoji, line)
    }

    /// 面板峰谷卡的结构化展示数据：与 evaluate 共用同一套判定与时间措辞
    struct Display {
        let isPeak: Bool
        let badge: String        // 非高峰 / 高峰中
        let discount: String     // 5 折 / 原价
        let nextLabel: String    // 下次高峰开始 / 下次非高峰开始
        let nextTime: String     // 今天 14:00 / 明天 14:00 / 11-09 14:00 / 今天 18:00
    }

    static func display(at date: Date = Date()) -> Display {
        let c = cal.dateComponents([.year, .month, .day, .hour, .weekday], from: date)
        if isPeakMoment(c) {
            // 高峰窗口固定 14:00–18:00，结束时刻即当天 18:00（与 evaluate 文案「18:00 后恢复 5 折」同源）
            let end = cal.date(bySettingHour: 18, minute: 0, second: 0, of: date)!
            return Display(isPeak: true, badge: "高峰中", discount: "原价",
                           nextLabel: "下次非高峰开始", nextTime: relativeDayText(end, time: "18:00", at: date))
        }
        return Display(isPeak: false, badge: "非高峰", discount: "5 折",
                       nextLabel: "下次高峰开始", nextTime: relativeDayText(nextPeakStart(date), time: "14:00", at: date))
    }
}


// 从应用直接启动更新子进程，保留 TCC 的责任应用归属。
// nohup 与独立的临时脚本确保应用退出换包后，子进程仍能完成更新或回滚。
// 进度在下拉面板内原位展示（更新按钮变进度行），不再弹独立窗口、不抢占焦点：
// 任务与 UI 解耦，关闭面板不影响更新，重开面板时根据这里的状态恢复进度行；
// 失败另用 alert 兜底，因为那一刻面板可能已经关闭。
final class UpdateProgressController: NSObject {
    static let shared = UpdateProgressController()
    static let didChangeNotification = Notification.Name("GlmUsage.UpdateProgress.didChange")

    enum Phase: Equatable {
        case idle, preparing, downloading, verifying, staging, installing, finished, failed
    }

    private(set) var phase: Phase = .idle
    private(set) var fraction: Double = 0   // 仅 downloading 阶段有意义，0–100
    /// 进行中（含安装重启阶段）；失败/结束后恢复为可点击的更新按钮
    var isActive: Bool { [.preparing, .downloading, .verifying, .staging, .installing].contains(phase) }
    var statusLine: String {
        switch phase {
        case .idle: return ""
        case .preparing: return "正在准备更新…"
        case .downloading: return "正在下载更新… \(Int(fraction))%"
        case .verifying: return "正在校验更新…"
        case .staging: return "正在准备安装…"
        case .installing: return "正在安装并重启…"
        case .finished: return "更新完成，正在重启…"
        case .failed: return "更新失败"
        }
    }
    /// 安装阶段的重启预告：用户需要知道应用即将自己退出，不是异常消失
    var detailLine: String? {
        phase == .installing ? "应用将自动退出并重启，无需手动操作" : nil
    }

    private static let progressPercentRegex = try? NSRegularExpression(pattern: #"([0-9]+(?:\.[0-9]+)?)%"#)

    private var timer: Timer?
    private var directory: URL?

    func start(script: String, tag: String, appPath: String) {
        guard !isActive else { return }   // 进度行已替换按钮，这里再兜底防重入
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("usage-update-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            directory = dir
            let copiedScript = dir.appendingPathComponent("update.sh")
            try FileManager.default.copyItem(atPath: script, toPath: copiedScript.path)
            let wrapper = dir.appendingPathComponent("run.sh")
            let wrapperText = """
            #!/bin/bash
            cd "$1" || exit 1
            export UPDATE_PROGRESS_FILE="$1/progress"
            /bin/bash "$1/update.sh" "$2" "$3" > "$1/log" 2>&1
            result=$?
            printf '%s' "$result" > "$1/result.tmp" && /bin/mv "$1/result.tmp" "$1/result"
            if [ "$result" -ne 0 ] && /usr/bin/grep -q '4/5' "$1/log"; then
                detail=$(/usr/bin/grep '!!' "$1/log" | /usr/bin/tail -1)
                /usr/bin/osascript - "${detail:-更新未完成，请查看日志。}" "$1/log" <<'APPLESCRIPT' >/dev/null 2>&1
            on run argv
                display dialog ((item 1 of argv) & return & return & "日志：" & (item 2 of argv)) with title "更新失败" buttons {"好"} default button 1 with icon caution
            end run
            APPLESCRIPT
            fi
            if [ "$result" -eq 0 ]; then /bin/sleep 5; /bin/rm -rf "$1"; fi
            exit "$result"
            """
            try wrapperText.write(to: wrapper, atomically: true, encoding: .utf8)
            phase = .preparing
            fraction = 0
            notify()
            let launch = Process()
            launch.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
            launch.arguments = ["/bin/bash", wrapper.path, dir.path, tag, appPath]
            launch.currentDirectoryURL = dir
            launch.standardInput = FileHandle.nullDevice
            launch.standardOutput = FileHandle.nullDevice; launch.standardError = FileHandle.nullDevice
            try launch.run()
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.refresh() }
        } catch {
            finishError("无法启动更新，请稍后重试。")
        }
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    private func setPhase(_ newPhase: Phase, fraction newFraction: Double? = nil) {
        let changed = phase != newPhase || (newFraction.map { $0 != fraction } ?? false)
        phase = newPhase
        if let newFraction = newFraction { fraction = newFraction }
        if changed { notify() }
    }

    /// 从 update.sh 日志解析当前更新阶段（纯函数，--self-test 覆盖无 v 前缀 tag 与全阶段识别）。
    static func phase(fromLog log: String) -> Phase? {
        if log.contains("4/5") || log.contains("5/5") { return .installing }
        if log.contains("3/5") { return .staging }
        if log.contains("2/5") { return .verifying }
        if log.contains("==> 下载 ") { return .downloading }
        return nil
    }

    private func refresh() {
        guard let dir = directory else { return }
        let log = (try? String(contentsOf: dir.appendingPathComponent("log"), encoding: .utf8)) ?? ""
        if let detected = Self.phase(fromLog: log) {
            if detected == .downloading {
                var value: Double?
                if let text = try? String(contentsOf: dir.appendingPathComponent("progress"), encoding: .utf8),
                   let regex = Self.progressPercentRegex,
                   let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
                   let range = Range(match.range(at: 1), in: text) {
                    value = Double(text[range])
                }
                setPhase(.downloading, fraction: value)   // 百分比尚未写出时保留旧值
            } else {
                setPhase(detected)
            }
        }
        if let result = try? String(contentsOf: dir.appendingPathComponent("result"), encoding: .utf8) {
            if result != "0" {
                let detail = log.components(separatedBy: .newlines).last(where: { $0.contains("!!") }) ?? "更新未完成，请查看日志。"
                finishError(detail.replacingOccurrences(of: "!! ", with: ""))
            } else {
                // 正常路径下旧进程已被脚本替换重启，走不到这里；兜底停止轮询
                timer?.invalidate(); timer = nil
                setPhase(.finished)
            }
        }
    }

    private func finishError(_ detail: String) {
        timer?.invalidate(); timer = nil
        phase = .failed
        notify()   // 先恢复面板里的更新按钮，再模态弹窗
        let alert = NSAlert(); alert.messageText = "更新失败"; alert.informativeText = detail
        if let dir = directory { alert.informativeText += "\n\n日志：\(dir.appendingPathComponent("log").path)" }
        alert.addButton(withTitle: "好"); alert.runModal()
        directory = nil
    }

    /// 视觉预览专用：不启动子进程，仅呈现进行中的进度行。
    func simulateForPreview(phase previewPhase: Phase, fraction previewFraction: Double) {
        phase = previewPhase
        fraction = previewFraction
    }
}

/// 下拉面板内的更新进度行：原位替换「新版本可用」按钮。
/// 自身订阅进度通知刷新文本与进度条，避免每 0.25s 重建整个面板；
/// 面板关闭后重开，buildPanel 会新建本行并同步到当前进度。
final class UpdateProgressRowView: NSView {
    private let status = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let bar = NSProgressIndicator()
    private var observer: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        status.font = .systemFont(ofSize: 12, weight: .semibold)
        status.maximumNumberOfLines = 1
        status.alignment = .left
        detail.font = .systemFont(ofSize: 10)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .left
        bar.style = .bar
        bar.translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in [status, bar, detail] {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        observer = NotificationCenter.default.addObserver(
            forName: UpdateProgressController.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.sync() }
        sync()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let observer = observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func sync() {
        let controller = UpdateProgressController.shared
        status.stringValue = controller.statusLine
        detail.stringValue = controller.detailLine ?? ""
        detail.isHidden = controller.detailLine == nil
        if controller.phase == .downloading {
            if bar.isIndeterminate { bar.stopAnimation(nil) }
            bar.isIndeterminate = false
            bar.minValue = 0; bar.maxValue = 100
            bar.doubleValue = controller.fraction
        } else {
            if !bar.isIndeterminate { bar.isIndeterminate = true }
            bar.startAnimation(nil)
        }
    }
}

// MARK: - 版本与更新检查（成熟项目惯例，Sparkle 生态同款语义：只认 GitHub Release，
// 不认 main 分支 commit——日常 push 与用户无关，发布了更高版本才提示。
// build.sh 打包时写 Info.plist 自定义键；就地更新脚本随包内置，见 Resources/update.sh）

/// 构建版本：build.sh 打包时写入产物 Info.plist 自定义键（CUBuildVersion，git describe），
/// 运行时读 Bundle。仓库模板没有该键 → 非 build.sh 产物（直接 swiftc 的裸二进制）为 unknown，
/// 此时更新检查自然禁用、菜单显示「版本 unknown」。不生成第二个 .swift：多文件编译下
/// 只有 main.swift 允许 top-level 代码，本文件的命令行入口依赖 top-level。
enum BuildInfo {
    static let version = (Bundle.main.infoDictionary?["CUBuildVersion"] as? String) ?? "unknown"
}

/// 更新判定的纯逻辑：Release 版本号比较（--self-test 覆盖）。
/// 提示的唯一触发条件是「GitHub 发布了更高版本的 Release」；commit hash 回答的是
/// 「分支动没动」，不代表存在可安装的新版本。
enum UpdateCheck {
    static let apiURL = URL(string: "https://api.github.com/repos/JUNX7764/Glmusage/releases?per_page=20")!
    static let releasesPage = URL(string: "https://github.com/JUNX7764/Glmusage/releases")!
    /// GitHub 匿名限额 60 次/小时/IP，30 分钟一查仅 2 次/小时；ETag/304 条件请求不耗配额
    static let interval: TimeInterval = 30 * 60

    /// 版本号归一化：v1.0.1 / v1.0.1-3-gabc / v1.0.1-dirty → [1, 0, 1]；
    /// 破折号后缀（预发布/dirty/git describe 尾巴）丢弃，任一段非数字视为无法比较
    static func normalized(_ v: String) -> [Int]? {
        var core = v.trimmingCharacters(in: .whitespaces).lowercased()
        guard !core.isEmpty else { return nil }
        if core.hasPrefix("v") { core.removeFirst() }
        if let dash = core.firstIndex(of: "-") { core = String(core[..<dash]) }
        guard !core.isEmpty else { return nil }
        var parts: [Int] = []
        for seg in core.split(separator: ".") {
            guard let n = Int(seg), n >= 0 else { return nil }
            parts.append(n)
        }
        return parts.isEmpty ? nil : parts
    }

    static func canCompare(local: String, remote: String) -> Bool {
        normalized(local) != nil && normalized(remote) != nil
    }

    /// 已装版本是否低于远端 Release 版本。任一侧无法解析（unknown / 裸二进制 / 非法 tag）
    /// = 不提示；逐段数值比较（1.10 > 1.9），短侧补 0（1.2 == 1.2.0）
    static func isOutdated(local: String, remote: String) -> Bool {
        guard var l = normalized(local), var r = normalized(remote) else { return false }
        if l.count < r.count { l.append(contentsOf: repeatElement(0, count: r.count - l.count)) }
        if r.count < l.count { r.append(contentsOf: repeatElement(0, count: l.count - r.count)) }
        for i in 0..<l.count where l[i] != r[i] {
            return l[i] < r[i]
        }
        return false
    }

    /// GitHub 按创建时间倒序返回 Release；空 Release 或附件上传不完整时跳过，
    /// 与 update.sh 选择同一个「最近可安装版本」，避免提示后下载 404。
    static func latestDownloadableRelease(in releases: [[String: Any]]) -> (tag: String, notes: String)? {
        for release in releases {
            guard let tag = release["tag_name"] as? String, normalized(tag) != nil,
                  release["draft"] as? Bool != true, release["prerelease"] as? Bool != true
            else { continue }
            let assets = release["assets"] as? [[String: Any]] ?? []
            let names = Set(assets.compactMap { $0["name"] as? String })
            if names.contains("GlmUsage.zip") && names.contains("GlmUsage.zip.sha256") {
                return (tag, release["body"] as? String ?? "")
            }
        }
        return nil
    }
    static func latestDownloadableTag(in releases: [[String: Any]]) -> String? {
        latestDownloadableRelease(in: releases)?.tag
    }
    static func displayNotes(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "本版本暂未提供详细更新说明" }
        return trimmed.components(separatedBy: .newlines).map { line in
            var value = line
            if let range = value.range(of: #"^#{1,6}\s+"#, options: .regularExpression) { value.removeSubrange(range) }
            if let range = value.range(of: #"^\s*[-*]\s+"#, options: .regularExpression) { value.replaceSubrange(range, with: "• ") }
            return value.replacingOccurrences(of: "**", with: "")
        }.joined(separator: "\n")
    }
}

/// 更新检查状态：低频匿名请求 GitHub，失败静默保留旧结论（不打扰主刷新，也不弹任何东西）。
/// 状态只在主线程读写（回调统一 dispatch 回主线程），无需加锁。
final class UpdateChecker {
    static let shared = UpdateChecker()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        return URLSession(configuration: config)
    }()
    private(set) var available = false
    private(set) var targetTag: String?
    private(set) var releaseNotes = ""
    private var etag: String?
    private var lastCheck: Date?
    private var inFlight = false
    private var completions: [() -> Void] = []
    private var hasValidResult = false
    private(set) var lastError: String?

    /// force=false 时按 interval 节流；completion 固定主线程回调
    func check(force: Bool = false, completion: @escaping () -> Void = {}) {
        if BuildInfo.version == "unknown" { completion(); return }   // 非 build.sh 产物：无版本可比，不发请求
        if inFlight { completions.append(completion); return }
        if !force, let last = lastCheck, Date().timeIntervalSince(last) < UpdateCheck.interval {
            completion()
            return
        }
        inFlight = true
        completions.append(completion)
        var req = URLRequest(url: UpdateCheck.apiURL, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalCacheData   // ETag/304 语义自己管，不用 URLCache
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("GlmUsage/1.0 (menubar; update check)", forHTTPHeaderField: "User-Agent")
        if let etag = etag { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        Self.session.dataTask(with: req) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.inFlight = false
                self.lastCheck = Date()
                let http = resp as? HTTPURLResponse
                if http?.statusCode == 304 && self.hasValidResult {
                    self.lastError = nil
                    // 内容未变：结论保持
                } else if err == nil, let data = data, http?.statusCode == 200,
                          let releases = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                    self.lastError = nil
                    self.hasValidResult = true
                    if let release = UpdateCheck.latestDownloadableRelease(in: releases) {
                        let tag = release.tag
                        self.releaseNotes = release.notes
                        self.available = UpdateCheck.isOutdated(local: BuildInfo.version, remote: tag)
                        self.targetTag = self.available ? tag : nil
                    } else {
                        self.available = false
                        self.targetTag = nil
                        self.releaseNotes = ""
                    }
                    if let e = http?.value(forHTTPHeaderField: "ETag"), !e.isEmpty { self.etag = e }
                } else { self.lastError = "检查失败，请稍后重试" }
                let callbacks = self.completions; self.completions.removeAll()
                callbacks.forEach { $0() }
            }
        }.resume()
    }
}

// MARK: - App

final class GLMPanelStack: NSStackView { override var isFlipped: Bool { true } }

// 面板根容器：底栏退出按钮移除后 ⌘Q 失去常驻 responder（NSMenuItem keyEquivalent 仅在
// 菜单跟踪期间有效），在此兜底拦截面板窗口内的 ⌘Q 转交 onQuit；其余按键原样交还
// super（子视图遍历继续，刷新按钮的 ⌘R 不受影响）。
final class GLMPanelRootView: NSView {
    var quitHandler: (() -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // 修饰键精确匹配 ⌘Q（不含 ⇧/⌥/⌃）：⌘⇧Q 是系统注销快捷键，宽匹配会抢走它
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "q" {
            quitHandler?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

enum GLMPanelBackgroundStyle: String, CaseIterable {
    case solid, liquidGlass, classicMaterial
    static let defaultsKey = "panelBackgroundStyle"
    var title: String {
        switch self { case .solid: return "纯色"; case .liquidGlass: return "液态玻璃"; case .classicMaterial: return "经典毛玻璃" }
    }
    static func parse(_ raw: String?) -> Self { Self(rawValue: raw ?? "") ?? .solid }
    func effective(liquidSupported: Bool, reduceTransparency: Bool) -> Self {
        if reduceTransparency { return .solid }
        return self == .liquidGlass && !liquidSupported ? .classicMaterial : self
    }
}

final class GLMPanelBackground: NSView {
    var opacity: CGFloat = 1 { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(opacity).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

// Colors describe remaining credit, including a neutral unknown state.
enum GLMRemainingColor {
    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: 1)
    }

    /// 明暗两态动态色：余量色阶与峰谷卡主题色（GLMPeakTint）共用同一解码与外观解析
    static func dynamic(_ dark: UInt32, _ light: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        }
    }

    static func color(_ remaining: Double?) -> NSColor {
        NSColor(name: nil) { appearance in
            color(remaining, appearance: appearance)
        }
    }

    static func color(_ remaining: Double?, appearance: NSAppearance) -> NSColor {
        guard let r = remaining else { return .labelColor }
        let percent = Int((r * 100).rounded())
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if percent >= 80 { return rgb(dark ? 0x96CDA7 : 0x3E8660) }
        if percent >= 40 { return .labelColor }
        if percent >= 20 { return rgb(dark ? 0xE5A37D : 0xB46539) }
        return rgb(dark ? 0xF08B94 : 0xC8404A)
    }
}
final class GLMPanelCard: NSView {
    static let contentInset: CGFloat = 14
    static let verticalInset: CGFloat = 12

    let content = GLMPanelStack()

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.5
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: Self.verticalInset),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.verticalInset),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.contentInset),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.contentInset)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.035).cgColor
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class GLMPanelAction: NSButton {
    var prominent = false { didSet { needsDisplay = true } }
    var subtleBackground = false { didSet { needsDisplay = true } }
    // pillNeutral：版本胶囊专用新视觉态（常驻 6% / hover 12%），只影响该按钮，
    // 不改动其他按钮的普通 hover 分支（0/8%）
    var pillNeutral = false { didSet { needsDisplay = true } }
    private var hovered = false { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color: NSColor
            if prominent {
                color = GLMPeakTint.prominentFill.withAlphaComponent(hovered ? 0.8 : 1)
            } else if subtleBackground {
                color = GLMPeakTint.accent.withAlphaComponent(hovered ? 0.28 : 0.18)
            } else if pillNeutral {
                color = NSColor.labelColor.withAlphaComponent(hovered ? 0.12 : 0.06)
            } else {
                color = NSColor.labelColor.withAlphaComponent(hovered ? 0.08 : 0)
            }
            layer?.backgroundColor = color.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    // 行内文本和图标只负责显示；整个按钮区域统一接收鼠标事件。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let parent = superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }
    // 面板每 10s 重建、行随布局/滚动在光标下位移时，.inVisibleRect 的合成 enter 可能带过期
    // 位置，area 在 updateTrackingAreas 被换新时配对的 exit 也可能被吞掉，高亮就残留在
    // 鼠标并不在的行上。enter 用实时光标位置校验；area 换新时自查一次，补发丢失的 exit。
    private var mouseIsInside: Bool {
        guard let win = window else { return false }
        let point = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
        return bounds.contains(convert(point, from: nil))
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        if hovered && !mouseIsInside { hovered = false }
    }
    override func mouseEntered(with event: NSEvent) { hovered = mouseIsInside }
    override func mouseExited(with event: NSEvent) { hovered = false }
    // 离线回归只读钩子：断言「悬停高亮 ⇔ 真实光标在视图内」（逐卡替换后无 hover 残留）
    var isHoveredForTesting: Bool { hovered }
}

// 6px 更新提示圆点（版本胶囊右上角钉挂，可越出按钮边界 2pt）：accent 主题色随明暗外观
// 即时刷新；纯展示不参与命中——GLMPanelAction.hitTest 对 bounds 内点一律返回按钮自身，
// 圆点不会截获点击（点击区域保持整个胶囊）。
final class GLMAccentDotView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = GLMPeakTint.accent.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

// 峰谷卡状态胶囊：非高峰绿 / 高峰低饱和暖色，浅底深字（色值与 GLMRemainingColor 同源，共用其动态色解码）
// 主题绿 accent 统一在此定义，全面板所有绿色元素（图标/count badge/token 列/subtle 按钮/prominent 按钮）均引用此值
enum GLMPeakTint {
    static var accent: NSColor { GLMRemainingColor.dynamic(0x96CDA7, 0x3E8660) }   // 主题绿：折扣数字、非高峰胶囊、图标 tint、按钮底色
    static var warm: NSColor { GLMRemainingColor.dynamic(0xE5A37D, 0xB46539) }     // 低饱和暖色：高峰胶囊
    // prominent 按钮深色底（与 accent 同色系，更深）
    static var prominentFill: NSColor { NSColor(srgbRed: 0.04, green: 0.32, blue: 0.22, alpha: 1) }
}

// 只读胶囊，不接收鼠标事件；底色与文字色在 updateLayer 内按当前外观解析，明暗切换即时生效
final class GLMPeakBadge: NSView {
    private let textField: NSTextField
    private let dotView = NSView()
    let isPeak: Bool

    init(isPeak: Bool, text: String) {
        self.isPeak = isPeak
        textField = NSTextField(labelWithString: text)
        textField.font = .systemFont(ofSize: 10, weight: .semibold)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8.5
        layer?.masksToBounds = true
        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 2.5
        addSubview(dotView)
        textField.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textField)
        NSLayoutConstraint.activate([
            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dotView.centerYAnchor.constraint(equalTo: textField.centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 5),
            dotView.heightAnchor.constraint(equalToConstant: 5),
            textField.topAnchor.constraint(equalTo: topAnchor, constant: 2.5),
            textField.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2.5),
            textField.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 4),
            textField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        ])
        setAccessibilityLabel(isPeak ? "当前高峰，积分全价" : "当前非高峰，积分 5 折")
    }

    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let tint = isPeak ? GLMPeakTint.warm : GLMPeakTint.accent
            layer?.backgroundColor = tint.withAlphaComponent(dark ? 0.16 : 0.13).cgColor
            dotView.layer?.backgroundColor = tint.cgColor
            textField.textColor = tint
        }
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

final class GLMQuotaBar: NSView {
    private static let barHeight: CGFloat = 8
    let remaining: Double?
    init(_ remaining: Double?) { self.remaining = remaining; super.init(frame: .zero); translatesAutoresizingMaskIntoConstraints = false; heightAnchor.constraint(equalToConstant: Self.barHeight).isActive = true }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        let radius = Self.barHeight / 2
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        if let remaining = remaining {
            GLMRemainingColor.color(remaining).setFill()
            let fill = NSRect(x: 0, y: 0, width: bounds.width * CGFloat(max(0, min(1, remaining))), height: bounds.height)
            NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

// 浅底圆角小底座：头部套餐 badge 与两项比较条共用（跟随明暗外观重画）
final class GLMPillBackground: NSView {
    var radius: CGFloat = 4
    var backgroundAlpha: CGFloat = 0.12
    var planTier: GLMPlanTier?
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // wantsLayer 必须自建：updateLayer 只在 layer-backed 时被调用，
        // cornerRadius 不设会退化成直角矩形（badge 参考图为圆角 pill）
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.cornerRadius = radius
            layer?.masksToBounds = true
            let base: NSColor = planTier?.theme ?? .secondaryLabelColor
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.backgroundColor = base.withAlphaComponent(planTier == nil ? backgroundAlpha : (dark ? 0.19 : 0.10)).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

// MARK: - 每日用量柱状图（近 30 天，含今日部分累计）
//
// 数据只来自慢项刷新缓存（GLMDayBucket）：悬停/点击/键盘选择全部读内存，
// 不联网、不重算历史、无独立定时器。命中区域覆盖整天宽度（缺失/零值日也能读取）；
// 鼠标离开保留最后选中值；左右方向键切换日期。

final class GLMDailyChartCanvas: NSView {
    private var buckets: [GLMDayBucket] = []
    private(set) var selectedIndex = 0
    /// 选中变化回调（含键盘/鼠标）；上层仅记录状态用于面板重建，不触发刷新
    var onSelect: ((Int) -> Void)?
    private var trackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill() }
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { noteFocusRingMaskChanged() }
        return accepted
    }
    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { noteFocusRingMaskChanged() }
        return accepted
    }

    /// 当前全部日桶（只读暴露给区块视图与离线测试）
    var dayBuckets: [GLMDayBucket] { buckets }

    func configure(buckets: [GLMDayBucket], initialIndex: Int) {
        self.buckets = buckets
        selectedIndex = clamped(initialIndex)
        needsDisplay = true
        updateAccessibilityValue()
    }

    private func clamped(_ index: Int) -> Int {
        guard !buckets.isEmpty else { return 0 }
        return max(0, min(buckets.count - 1, index))
    }

    private var columnWidth: CGFloat {
        bounds.width / CGFloat(max(1, buckets.count))
    }

    private func dayIndex(atX x: CGFloat) -> Int {
        clamped(Int(x / max(1, columnWidth)))
    }

    private func select(_ index: Int) {
        let next = clamped(index)
        guard next != selectedIndex else { return }
        selectedIndex = next
        needsDisplay = true
        updateAccessibilityValue()
        onSelect?(next)
    }

    private var accent: NSColor { GLMPeakTint.accent }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.15).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        guard !buckets.isEmpty else { return }
        let maxTokens = buckets.compactMap { $0.tokens }.max() ?? 0
        let chartHeight = bounds.height - 3
        let width = min(6, columnWidth)
        let inset = (columnWidth - width) / 2
        for (index, bucket) in buckets.enumerated() {
            guard let tokens = bucket.tokens else { continue }   // 缺失日 = 缺口，不画、不当 0
            let x = CGFloat(index) * columnWidth + inset
            accent.withAlphaComponent(index == selectedIndex ? 1 : 0.4).setFill()
            if tokens == 0 {
                GLMPanelVisuals.dailyPath(in: NSRect(x: x, y: 1, width: width, height: 2), isZero: true).fill()   // 有记录的零日 = 基线短柱
            } else {
                let height = maxTokens > 0 ? max(3, chartHeight * CGFloat(tokens / maxTokens)) : 3
                GLMPanelVisuals.dailyPath(in: NSRect(x: x, y: 1, width: width, height: min(chartHeight, height)), isZero: false).fill()
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        installTrackingArea()
    }

    // 面板每 10s 重建、Popover 关开切换：不依赖 AppKit 时机，入窗/布局时主动重挂
    // （.inVisibleRect 让命中区跟随可见矩形，滚动后无需重建）
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installTrackingArea()
    }

    override func layout() {
        super.layout()
        installTrackingArea()
    }

    private func installTrackingArea() {
        if let old = trackingArea { removeTrackingArea(old); trackingArea = nil }
        guard window != nil else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let localX = convert(event.locationInWindow, from: nil).x
        if ProcessInfo.processInfo.environment["GLM_DAILY_DEBUG"] != nil {
            NSLog("GLM_DAILY_DEBUG mouseMoved localX=\(localX) idx=\(dayIndex(atX: localX))")
        }
        select(dayIndex(atX: localX))
    }

    override func mouseDown(with event: NSEvent) {
        let localX = convert(event.locationInWindow, from: nil).x
        if ProcessInfo.processInfo.environment["GLM_DAILY_DEBUG"] != nil {
            NSLog("GLM_DAILY_DEBUG mouseDown localX=\(localX) idx=\(dayIndex(atX: localX))")
        }
        select(dayIndex(atX: localX))
        window?.makeFirstResponder(self)   // 点击后即可用方向键继续切换
    }

    // 鼠标离开图表：保留最后选中值，不跳回末日
    override func mouseExited(with event: NSEvent) {}

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: select(selectedIndex - 1)   // ←
        case 124: select(selectedIndex + 1)   // →
        default: super.keyDown(with: event)
        }
    }

    private func updateAccessibilityValue() {
        guard let bucket = buckets.indices.contains(selectedIndex) ? buckets[selectedIndex] : nil else {
            setAccessibilityValue(""); return
        }
        let tokens = bucket.tokens.map { "\(Fmt.tokens($0)) tokens" } ?? "数据不足"
        setAccessibilityValue("\(GLMDailyUsageSectionView.dayText(for: bucket.day)) \(tokens)")
    }
}

// 两项比较：单行浅底圆角条 + 中间竖分隔线，两半各「标签+数值」靠近并整体居中，
// 高约 30pt；数值按变化方向着色，缺数文案留在对应半区，不串组。
final class GLMComparisonStrip: NSView {
    private struct Entry {
        let caption: NSTextField
        let chip: GLMDeltaChip
        let row: NSStackView
    }
    private var entries: [Entry] = []
    private var stripHeight: NSLayoutConstraint!
    private var stackHeight: NSLayoutConstraint!
    private var dividerHeights: [NSLayoutConstraint] = []
    private var isTwoRows = false

    init(pairs: [(label: String, outcome: GLMUsageComparison.Outcome)]) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stripHeight = heightAnchor.constraint(equalToConstant: 30)
        stripHeight.isActive = true
        let background = GLMPillBackground()
        background.radius = 6; background.backgroundAlpha = 0.02
        background.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        let stack = NSStackView()
        stack.orientation = .horizontal; stack.distribution = .fill
        stack.alignment = .centerY; stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        stackHeight = stack.heightAnchor.constraint(equalToConstant: 30)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: centerYAnchor), stackHeight,
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4)
        ])
        var firstHalf: NSView?
        for (index, pair) in pairs.enumerated() {
            if index > 0 {
                let divider = NSBox(); divider.boxType = .separator
                divider.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(divider)
                let h = divider.heightAnchor.constraint(equalToConstant: 18)
                dividerHeights.append(h)
                NSLayoutConstraint.activate([divider.widthAnchor.constraint(equalToConstant: 1), h])
            }
            let half = NSView()
            half.translatesAutoresizingMaskIntoConstraints = false
            half.toolTip = index == 0 ? "今日（未结束）与前一日比较" : "最近 7 天（含今日）与此前 7 天比较"
            stack.addArrangedSubview(half)
            half.heightAnchor.constraint(equalTo: stack.heightAnchor).isActive = true
            if let firstHalf {
                half.widthAnchor.constraint(equalTo: firstHalf.widthAnchor).isActive = true
            } else { firstHalf = half }
            let caption = NSTextField(labelWithString: pair.label)
            caption.font = .systemFont(ofSize: 10)
            caption.textColor = .secondaryLabelColor
            let valueColor: NSColor
            switch pair.outcome.direction {
            case .increase:
                valueColor = NSColor(name: nil) { appearance in
                    let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    return dark ? NSColor(srgbRed: 0.44, green: 0.78, blue: 0.61, alpha: 1)
                                : NSColor(srgbRed: 0.13, green: 0.45, blue: 0.31, alpha: 1)
                }
            case .decrease:
                valueColor = NSColor(name: nil) { appearance in
                    let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    return dark ? NSColor(srgbRed: 0.91, green: 0.64, blue: 0.37, alpha: 1)
                                : NSColor(srgbRed: 0.64, green: 0.32, blue: 0.08, alpha: 1)
                }
            case .neutral: valueColor = .secondaryLabelColor
            }
            let chip = GLMDeltaChip(text: pair.outcome.text, foreground: valueColor)
            let row = NSStackView(views: [caption, chip])
            row.orientation = .horizontal; row.alignment = .centerY; row.spacing = 4
            row.translatesAutoresizingMaskIntoConstraints = false
            half.addSubview(row)
            NSLayoutConstraint.activate([
                row.centerXAnchor.constraint(equalTo: half.centerXAnchor),
                row.centerYAnchor.constraint(equalTo: half.centerYAnchor),
                row.widthAnchor.constraint(lessThanOrEqualTo: half.widthAnchor)
            ])
            entries.append(Entry(caption: caption, chip: chip, row: row))
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func layout() {
        super.layout()
        guard bounds.width > 0, !entries.isEmpty else { return }
        let available = bounds.width - 8 - CGFloat(max(0, entries.count - 1))
        let halfWidth = max(0, available / CGFloat(entries.count))
        let next = entries.contains {
            GLMDeltaChip.requiresTwoRows(halfWidth: halfWidth,
                captionWidth: $0.caption.intrinsicContentSize.width,
                chipWidth: $0.chip.intrinsicContentSize.width)
        }
        guard next != isTwoRows else { return }
        isTwoRows = next
        for entry in entries {
            entry.row.orientation = next ? .vertical : .horizontal
            entry.row.alignment = next ? .centerX : .centerY
            entry.row.spacing = next ? 2 : 4
        }
        stripHeight.constant = next ? 44 : 30
        stackHeight.constant = next ? 44 : 30
        dividerHeights.forEach { $0.constant = next ? 30 : 18 }
    }
}

// 「每日用量」整块：标题行 + 选中行 + 柱图 + 刻度 + 比较条。
// buckets=nil（无数据）显示明确空态：暂不可用 + 两项数据不足，
// 不画假柱、不补零、不写开发说明。
final class GLMDailyUsageSectionView: NSView {
    static let dateLabelIdentifier = NSUserInterfaceItemIdentifier("GLMDailyDateLabel")
    static let valueLabelIdentifier = NSUserInterfaceItemIdentifier("GLMDailyValueLabel")

    /// 选中日文案：今日柱为未走完的部分累计，日期加「（今日未结束）」后缀
    /// （CodexUsage 简析图同款口径）；跨午夜后选中的昨日自动不再带后缀。
    static func dayText(for day: Date, now: Date = Date()) -> String {
        let text = Fmt.monthDay(day)
        return day == Calendar.current.startOfDay(for: now) ? text + "（今日未结束）" : text
    }

    private let dateLabel = NSTextField(wrappingLabelWithString: "")
    private let valueLabel = GLMAnimatedTokenLabel { "\(Fmt.tokens($0)) Token" }
    private let canvas = GLMDailyChartCanvas()

    /// 柱图（供面板把每日图接进 key view loop，Tab/FKA 可达）
    var chartCanvas: GLMDailyChartCanvas { canvas }

    /// 折叠/展开按钮（供面板按可见顺序把每日图标题接进 key view loop）
    private(set) var toggleControl: NSView?

    init(buckets: [GLMDayBucket]?, selectedIndex: Int?, expanded: Bool,
         toggleTarget: AnyObject?, toggleAction: Selector, pendingNote: Bool = false, onSelect: @escaping (Int) -> Void) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = GLMPanelStack()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor)])

        // 标题行：折叠按钮与用量情况/MCP 同款（chevron + 整行可点，PRD §6.4）
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView(image: NSImage(systemSymbolName: GLMPanelVisuals.dailySymbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = GLMPeakTint.accent
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let title = NSTextField(wrappingLabelWithString: "每日用量")
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .labelColor
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let chevron = NSImageView(image: NSImage(systemSymbolName: expanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil) ?? NSImage())
        chevron.contentTintColor = .secondaryLabelColor
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
        chevron.widthAnchor.constraint(equalToConstant: 24).isActive = true
        chevron.heightAnchor.constraint(equalToConstant: 22).isActive = true
        // 旧值保留期间的简短提示（PRD §9「必要时显示简短待更新」；非技术脚注）
        if pendingNote {
            let pending = NSTextField(wrappingLabelWithString: "待更新")
            pending.font = .systemFont(ofSize: 10)
            pending.textColor = .secondaryLabelColor
            pending.lineBreakMode = .byTruncatingTail
            pending.maximumNumberOfLines = 1
            pending.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            header.addArrangedSubview(pending)
        }
        header.addArrangedSubview(icon)
        header.addArrangedSubview(title)
        header.addArrangedSubview(spacer)
        header.addArrangedSubview(chevron)
        // 整行可点折叠（与 section() 的板块标题同款）；状态在 AppDelegate，点击走 rebuildPanel
        header.translatesAutoresizingMaskIntoConstraints = false
        let toggle = GLMPanelAction(title: "", target: toggleTarget, action: toggleAction)
        toggle.isBordered = false
        toggle.wantsLayer = true
        toggle.layer?.cornerRadius = 6
        // 稳定身份（面板逐卡替换后按角色找回焦点 / 动态 key view 链按标识定位）
        toggle.identifier = NSUserInterfaceItemIdentifier("GLMRole.daily.toggle")
        let actionTitle = (expanded ? "收起" : "展开") + "每日用量"
        toggle.setAccessibilityLabel(actionTitle)
        toggle.toolTip = actionTitle
        toggle.addSubview(header)
        NSLayoutConstraint.activate([header.leadingAnchor.constraint(equalTo: toggle.leadingAnchor),
                                     header.trailingAnchor.constraint(equalTo: toggle.trailingAnchor),
                                     header.centerYAnchor.constraint(equalTo: toggle.centerYAnchor)])
        toggle.heightAnchor.constraint(equalToConstant: 26).isActive = true
        stack.addArrangedSubview(toggle)
        toggle.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        toggleControl = toggle

        // 折叠：仅保留标题行（待更新提示仍在），日期/柱图/刻度/比较条全部不入层级
        guard expanded else { return }

        // 选中行：所选日期 + Token 值；悬停立即切换，缺数据时显示「暂不可用」
        dateLabel.identifier = Self.dateLabelIdentifier
        dateLabel.font = .systemFont(ofSize: 11)
        dateLabel.textColor = .secondaryLabelColor
        dateLabel.lineBreakMode = .byTruncatingTail
        dateLabel.maximumNumberOfLines = 1
        valueLabel.identifier = Self.valueLabelIdentifier
        valueLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        valueLabel.textColor = .labelColor
        valueLabel.lineBreakMode = .byTruncatingTail
        valueLabel.maximumNumberOfLines = 1
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let selectionRow = NSStackView()
        selectionRow.orientation = .horizontal
        selectionRow.alignment = .centerY
        selectionRow.spacing = 6
        selectionRow.translatesAutoresizingMaskIntoConstraints = false
        selectionRow.addArrangedSubview(dateLabel)
        let midSpacer = NSView()
        midSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        midSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        selectionRow.addArrangedSubview(midSpacer)
        selectionRow.addArrangedSubview(valueLabel)
        stack.addArrangedSubview(selectionRow)
        selectionRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        guard let buckets = buckets, !buckets.isEmpty else {
            dateLabel.stringValue = "暂不可用"
            valueLabel.stringValue = ""
            canvas.isHidden = true
            let strip = GLMComparisonStrip(pairs: comparisonPairs(for: nil))
            stack.addArrangedSubview(strip)
            strip.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            return
        }

        // 默认选中最新一日（含今日窗口下即今日，未走完的部分累计），即使数据缺失也展示该日状态；
        // 面板打开期间重建保留选择。
        let defaultIndex = selectedIndex ?? buckets.count - 1
        canvas.configure(buckets: buckets, initialIndex: defaultIndex)
        canvas.focusRingType = .default
        canvas.identifier = NSUserInterfaceItemIdentifier("GLMRole.daily.canvas")   // 稳定身份：焦点恢复/键盘链定位
        canvas.onSelect = { [weak self] index in
            self?.syncSelection(index, animated: true)
            onSelect(index)
        }
        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.setAccessibilityLabel("近 30 天每日用量柱状图，可用左右方向键选择日期")
        // 有意不设 setAccessibilityElement(true)：实测会让 Full Keyboard Access 的 Tab 遍历
        // （走 a11y 树选焦点候选）跳过本视图，破坏 --preview-daily-test 的 Tab 可达硬门槛；
        // VoiceOver 用户仍可经日期/数值两个文本标签获取选中日信息
        canvas.heightAnchor.constraint(equalToConstant: 62).isActive = true
        stack.addArrangedSubview(canvas)
        canvas.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 日期刻度：首/中/末（与柱图两端对齐）
        let ticks = NSStackView()
        ticks.orientation = .horizontal
        ticks.distribution = .fillEqually
        ticks.spacing = 0
        ticks.translatesAutoresizingMaskIntoConstraints = false
        let tickDates = [buckets.first?.day, buckets[buckets.count / 2].day, buckets.last?.day].compactMap { $0 }
        let alignments: [NSTextAlignment] = [.left, .center, .right]
        for (tickDate, alignment) in zip(tickDates, alignments) {
            let tick = NSTextField(wrappingLabelWithString: Fmt.dayTick(tickDate))
            tick.font = .systemFont(ofSize: 10)
            tick.textColor = .secondaryLabelColor
            tick.alignment = alignment
            tick.lineBreakMode = .byTruncatingTail
            tick.maximumNumberOfLines = 1
            ticks.addArrangedSubview(tick)
        }
        stack.addArrangedSubview(ticks)
        ticks.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let strip = GLMComparisonStrip(pairs: comparisonPairs(for: buckets))
        stack.addArrangedSubview(strip)
        strip.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        stack.setCustomSpacing(6, after: ticks)
        syncSelection(canvas.selectedIndex)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func syncSelection(_ index: Int, animated: Bool = false) {
        let buckets = canvas.dayBuckets
        guard buckets.indices.contains(index) else { return }
        let bucket = buckets[index]
        dateLabel.stringValue = Self.dayText(for: bucket.day)
        valueLabel.textColor = bucket.tokens == nil ? .secondaryLabelColor : .labelColor
        valueLabel.setTokens(bucket.tokens, animated: animated)
    }

    private func comparisonPairs(for buckets: [GLMDayBucket]?) -> [(label: String, outcome: GLMUsageComparison.Outcome)] {
        let outcomes = GLMUsageComparison.dailyPair(buckets: buckets ?? [])
        return [("日环比", outcomes.dayOnDay), ("7日环比", outcomes.weekOnWeek)]
    }
}

// MARK: - 本周期额度分配柱状图（7 天 × 实际/预设/动态 三柱，credits 口径）
final class GLMCycleBudgetCanvas: NSView {
    private var budget: GLMCycleBudget?
    private(set) var selectedIndex = 0
    /// 选中变化回调（含键盘/鼠标）；上层仅记录状态用于面板重建，不触发刷新
    var onSelect: ((Int) -> Void)?
    private var trackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill() }
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { noteFocusRingMaskChanged() }
        return accepted
    }
    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { noteFocusRingMaskChanged() }
        return accepted
    }

    var cycleDays: [GLMCycleDay] { budget?.days ?? [] }

    func configure(budget: GLMCycleBudget?, initialIndex: Int) {
        self.budget = budget
        let count = budget?.days.count ?? 1
        selectedIndex = min(max(0, initialIndex), max(0, count - 1))
        needsDisplay = true
        updateAccessibilityValue()
    }

    private var columnWidth: CGFloat { bounds.width / CGFloat(max(1, budget?.days.count ?? 1)) }
    private func clamped(_ index: Int) -> Int {
        guard let days = budget?.days, !days.isEmpty else { return 0 }
        return max(0, min(days.count - 1, index))
    }
    private func dayIndex(atX x: CGFloat) -> Int {
        clamped(Int(x / max(1, columnWidth)))
    }
    private func select(_ index: Int) {
        let next = clamped(index)
        guard next != selectedIndex else { return }
        selectedIndex = next
        needsDisplay = true
        updateAccessibilityValue()
        onSelect?(next)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.15).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        guard let days = budget?.days, !days.isEmpty else { return }
        let chartHeight = bounds.height - 3
        let groupWidth = columnWidth
        let barWidth = min(9, max(4, (groupWidth - 6) / 3))
        let barGap: CGFloat = 1
        let groupSpan = barWidth * 3 + barGap * 2
        let inset = (groupWidth - groupSpan) / 2
        let today = Calendar.current.startOfDay(for: Date())
        var maxValue = 0.0
        for day in days {
            maxValue = max(maxValue, day.preset)
            if let value = day.dynamic { maxValue = max(maxValue, value) }
            if let value = day.actual { maxValue = max(maxValue, value) }
        }
        func barHeight(_ value: Double) -> CGFloat {
            guard maxValue > 0 else { return 3 }
            return min(chartHeight, max(3, chartHeight * CGFloat(value / maxValue)))
        }
        for (index, day) in days.enumerated() {
            let selected = index == selectedIndex
            let future = day.date > today
            // 未来日整体降透明：预设/动态仍有参考价值，实际柱本就不存在
            let dim = future ? 0.45 : 1.0
            if selected {
                NSColor.labelColor.withAlphaComponent(0.06).setFill()
                NSRect(x: CGFloat(index) * groupWidth, y: 1, width: groupWidth, height: bounds.height - 1).fill()
            }
            let originX = CGFloat(index) * groupWidth + inset
            func drawBar(_ value: Double?, _ color: NSColor, slot: Int) {
                guard let value = value else { return }
                let x = originX + CGFloat(slot) * (barWidth + barGap)
                color.withAlphaComponent(selected ? dim : 0.75 * dim).setFill()
                if value <= 0 {
                    NSRect(x: x, y: 1, width: barWidth, height: 2).fill()   // 零值 = 基线短柱
                } else {
                    NSRect(x: x, y: 1, width: barWidth, height: barHeight(value)).fill()
                }
            }
            drawBar(day.preset, .secondaryLabelColor, slot: 0)   // 静态预设：灰
            drawBar(day.dynamic, .systemOrange, slot: 1)         // 动态预设：橙
            drawBar(day.actual, GLMPeakTint.accent, slot: 2)     // 实际：主色
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        installTrackingArea()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installTrackingArea()
    }
    override func layout() {
        super.layout()
        installTrackingArea()
    }
    private func installTrackingArea() {
        if let old = trackingArea { removeTrackingArea(old); trackingArea = nil }
        guard window != nil else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }
    override func mouseMoved(with event: NSEvent) {
        select(dayIndex(atX: convert(event.locationInWindow, from: nil).x))
    }
    override func mouseDown(with event: NSEvent) {
        select(dayIndex(atX: convert(event.locationInWindow, from: nil).x))
        window?.makeFirstResponder(self)   // 点击后即可用方向键继续切换
    }
    override func mouseExited(with event: NSEvent) {}   // 离开图表：保留最后选中值
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: select(selectedIndex - 1)   // ←
        case 124: select(selectedIndex + 1)   // →
        default: super.keyDown(with: event)
        }
    }

    private func updateAccessibilityValue() {
        guard let days = budget?.days, days.indices.contains(selectedIndex) else {
            setAccessibilityValue(""); return
        }
        let day = days[selectedIndex]
        let actual = day.actual.map { "实际 \(Fmt.credits($0))" } ?? "未来日"
        let dynamic = day.dynamic.map { "动态 \(Fmt.credits($0))" } ?? "动态未知"
        setAccessibilityValue("\(Fmt.monthDay(day.date)) 预设 \(Fmt.credits(day.preset)) \(actual) \(dynamic)")
    }
}

// 「本周期额度分配」整块：标题行 + 选中行 + 三柱图 + 逐日刻度 + 图例 + 汇总行。
// 与「每日用量」同构（可折叠、悬停/键盘选日），数据为 credits 口径的周期 7 天。
final class GLMCycleBudgetSectionView: NSView {
    private let dateLabel = NSTextField(wrappingLabelWithString: "")
    private let valueLabel = NSTextField(wrappingLabelWithString: "")
    private let canvas = GLMCycleBudgetCanvas()

    /// 柱图（供面板把周期图接进 key view loop，Tab/FKA 可达）
    var chartCanvas: GLMCycleBudgetCanvas { canvas }

    /// 汇总行文案：周期剩余 + 未来天数 + 未来日均值（按未过自然日简单平均，逐日权重差异看动态柱）。
    /// 分组 D7 = 重置日−1，future 耗尽后到重置点还可能隔着「重置日上午」半天，按重置时刻措辞。
    static func summaryText(for budget: GLMCycleBudget?, now: Date = Date()) -> String {
        guard let budget = budget else { return "" }
        let future = budget.futureDayCount(now: now)
        if future > 0 {
            let average = budget.remaining / Double(future)
            return "周期剩余 \(Fmt.credits(budget.remaining)) credits · 剩 \(future) 天 · 日均约 \(Fmt.credits(average))"
        }
        let resetsToday = Calendar.current.isDate(budget.reset, inSameDayAs: now)
        return "周期剩余 \(Fmt.credits(budget.remaining)) credits · \(resetsToday ? "今日重置" : "明日重置")"
    }

    init(budget: GLMCycleBudget?, hasData: Bool, pendingNote: Bool, selectedIndex: Int?, expanded: Bool,
         toggleTarget: AnyObject?, toggleAction: Selector, onSelect: @escaping (Int) -> Void) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = GLMPanelStack()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor)])

        // 标题行：与「每日用量」同款（chevron + 整行可点折叠）
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView(image: NSImage(systemSymbolName: "chart.bar.fill", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = GLMPeakTint.accent
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let title = NSTextField(wrappingLabelWithString: "本周期额度分配")
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .labelColor
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let chevron = NSImageView(image: NSImage(systemSymbolName: expanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil) ?? NSImage())
        chevron.contentTintColor = .secondaryLabelColor
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
        chevron.widthAnchor.constraint(equalToConstant: 24).isActive = true
        chevron.heightAnchor.constraint(equalToConstant: 22).isActive = true
        if pendingNote {
            let pending = NSTextField(wrappingLabelWithString: "待更新")
            pending.font = .systemFont(ofSize: 10)
            pending.textColor = .secondaryLabelColor
            pending.lineBreakMode = .byTruncatingTail
            pending.maximumNumberOfLines = 1
            header.addArrangedSubview(pending)
        }
        header.addArrangedSubview(icon)
        header.addArrangedSubview(title)
        header.addArrangedSubview(spacer)
        header.addArrangedSubview(chevron)
        header.translatesAutoresizingMaskIntoConstraints = false
        let toggle = GLMPanelAction(title: "", target: toggleTarget, action: toggleAction)
        toggle.isBordered = false
        toggle.wantsLayer = true
        toggle.layer?.cornerRadius = 6
        // 稳定身份（面板逐卡替换后按角色找回焦点 / 动态 key view 链按标识定位）
        toggle.identifier = NSUserInterfaceItemIdentifier("GLMRole.cycle.toggle")
        let actionTitle = (expanded ? "收起" : "展开") + "本周期额度分配"
        toggle.setAccessibilityLabel(actionTitle)
        toggle.toolTip = actionTitle
        toggle.addSubview(header)
        NSLayoutConstraint.activate([header.leadingAnchor.constraint(equalTo: toggle.leadingAnchor),
                                     header.trailingAnchor.constraint(equalTo: toggle.trailingAnchor),
                                     header.centerYAnchor.constraint(equalTo: toggle.centerYAnchor)])
        toggle.heightAnchor.constraint(equalToConstant: 26).isActive = true
        stack.addArrangedSubview(toggle)
        toggle.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        guard expanded else { return }

        // 选中行：日期 + 三柱数值（实际/预设/动态 + 超出量）；缺数据时显示「暂不可用」
        dateLabel.font = .systemFont(ofSize: 11)
        dateLabel.textColor = .secondaryLabelColor
        dateLabel.lineBreakMode = .byTruncatingTail
        dateLabel.maximumNumberOfLines = 1
        valueLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        valueLabel.textColor = .labelColor
        valueLabel.lineBreakMode = .byTruncatingTail
        valueLabel.maximumNumberOfLines = 1
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let selectionRow = NSStackView()
        selectionRow.orientation = .horizontal
        selectionRow.alignment = .centerY
        selectionRow.spacing = 6
        selectionRow.translatesAutoresizingMaskIntoConstraints = false
        selectionRow.addArrangedSubview(dateLabel)
        let midSpacer = NSView()
        midSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        midSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        selectionRow.addArrangedSubview(midSpacer)
        selectionRow.addArrangedSubview(valueLabel)
        stack.addArrangedSubview(selectionRow)
        selectionRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        guard let budget = budget, !budget.days.isEmpty else {
            dateLabel.stringValue = hasData ? "暂无周期数据" : "暂不可用"
            valueLabel.stringValue = ""
            canvas.isHidden = true
            return
        }

        // 默认选中最新已过日（今日），面板打开期间重建保留选择
        let today = Calendar.current.startOfDay(for: Date())
        let elapsedIndex = max(0, budget.days.lastIndex(where: { $0.date <= today }) ?? 0)
        canvas.configure(budget: budget, initialIndex: selectedIndex ?? elapsedIndex)
        canvas.focusRingType = .default
        canvas.identifier = NSUserInterfaceItemIdentifier("GLMRole.cycle.canvas")   // 稳定身份：焦点恢复/键盘链定位
        canvas.onSelect = { [weak self] index in
            self?.syncSelection(index)
            onSelect(index)
        }
        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.setAccessibilityLabel("本周期 7 天额度分配柱状图，实际/预设/动态三柱，可用左右方向键选择日期")
        canvas.heightAnchor.constraint(equalToConstant: 62).isActive = true
        stack.addArrangedSubview(canvas)
        canvas.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 逐日刻度：星期几 + 日期；今天主色、周末橙（区分工作日/周末权重口径）
        let ticks = NSStackView()
        ticks.orientation = .horizontal
        ticks.distribution = .fillEqually
        ticks.spacing = 0
        ticks.translatesAutoresizingMaskIntoConstraints = false
        let weekdayNames = [2: "一", 3: "二", 4: "三", 5: "四", 6: "五", 7: "六", 1: "日"]
        for day in budget.days {
            let weekday = Calendar.current.component(.weekday, from: day.date)
            let tick = NSTextField(wrappingLabelWithString: "\(weekdayNames[weekday] ?? "?") \(Fmt.dayTick(day.date))")
            tick.font = .systemFont(ofSize: 9)
            tick.alignment = .center
            tick.lineBreakMode = .byTruncatingTail
            tick.maximumNumberOfLines = 1
            if day.date == today {
                tick.textColor = GLMPeakTint.accent
                tick.font = .systemFont(ofSize: 9, weight: .semibold)
            } else if day.isWeekend {
                tick.textColor = .systemOrange
            } else {
                tick.textColor = .secondaryLabelColor
            }
            ticks.addArrangedSubview(tick)
        }
        stack.addArrangedSubview(ticks)
        ticks.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 图例：三柱含义（颜色与画布一致）
        let legend = NSStackView()
        legend.orientation = .horizontal
        legend.alignment = .centerY
        legend.spacing = 4
        legend.translatesAutoresizingMaskIntoConstraints = false
        func legendItem(_ color: NSColor, _ text: String) {
            let swatch = NSView()
            swatch.wantsLayer = true
            swatch.layer?.backgroundColor = color.cgColor
            swatch.layer?.cornerRadius = 2
            swatch.translatesAutoresizingMaskIntoConstraints = false
            swatch.widthAnchor.constraint(equalToConstant: 8).isActive = true
            swatch.heightAnchor.constraint(equalToConstant: 8).isActive = true
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: 10)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            legend.addArrangedSubview(swatch)
            legend.addArrangedSubview(label)
        }
        legendItem(GLMPeakTint.accent, "实际")
        legendItem(.secondaryLabelColor, "预设")
        legendItem(.systemOrange, "动态")
        let legendSpacer = NSView()
        legendSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        legendSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        legend.addArrangedSubview(legendSpacer)
        stack.addArrangedSubview(legend)
        legend.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 汇总行：周期剩余 + 未来天数 + 日均
        let summary = NSTextField(wrappingLabelWithString: Self.summaryText(for: budget))
        summary.font = .systemFont(ofSize: 10)
        summary.textColor = .secondaryLabelColor
        summary.lineBreakMode = .byTruncatingTail
        summary.maximumNumberOfLines = 1
        stack.addArrangedSubview(summary)
        summary.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        stack.setCustomSpacing(4, after: ticks)

        syncSelection(canvas.selectedIndex)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func syncSelection(_ index: Int) {
        // 由 canvas 在选中变化时调用；直接改本块标签，不重建面板、不发请求
        let days = canvas.cycleDays
        guard days.indices.contains(index) else { return }
        let day = days[index]
        let now = Date()
        dateLabel.stringValue = day.date == Calendar.current.startOfDay(for: now)
            ? Fmt.monthDay(day.date) + "（今日未结束）"
            : Fmt.monthDay(day.date)
        var parts: [String] = []
        parts.append("实际 " + (day.actual.map { Fmt.credits($0) } ?? "—"))
        parts.append("预设 \(Fmt.credits(day.preset))")
        if let dynamic = day.dynamic {
            parts.append("动态 \(Fmt.credits(dynamic))")
            if let actual = day.actual, actual > day.preset {
                parts.append("超 \(Fmt.credits(actual - day.preset))")
            } else if let actual = day.actual, day.date <= now {
                parts.append("省 \(Fmt.credits(day.preset - actual))")
            }
        } else {
            parts.append("动态未知")
        }
        valueLabel.stringValue = parts.joined(separator: " · ")
        if let actual = day.actual, actual > day.preset, day.date <= now {
            valueLabel.textColor = .systemOrange
        } else {
            valueLabel.textColor = .labelColor
        }
    }
}

/// 拖放 data source 回归用 NSDraggingInfo 测试替身（validateDrop 只读 source/pasteboard）。
/// 仅用于直接调用 data source 方法验证拖放数据边界；真实鼠标拖拽由 Cua 验收，不以此冒充。
private final class GLMStubDraggingInfo: NSObject, NSDraggingInfo {
    private let stubPasteboard: NSPasteboard
    private let stubSource: AnyObject?
    init(pasteboard: NSPasteboard, source: AnyObject?) { stubPasteboard = pasteboard; stubSource = source }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { stubPasteboard }
    var draggingSource: Any? { stubSource }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination: Bool = false
    var numberOfValidItemsForDrop: Int = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private struct BarRenderKey: Equatable {
        let line1: StackImage.Line
        let line2: StackImage.Line
        let dark: Bool
        let toolTip: String
        let todayBar: StackImage.TodayBar?   // 今日柱进度随刷新变化，纳入去重键
    }

    private var statusItem: NSStatusItem!
    // 状态栏底色随全屏进出/深浅模式翻转时，KVO 触发按新外观重画（否则浅色栏上残留白色余量文字）；
    // setImage 也会再次触发 KVO 通知，用明暗主题快照去重防止 renderBar↔KVO 反馈循环
    private var statusItemAppearanceObs: NSKeyValueObservation?
    private var barThemeDark: Bool?
    private var lastBarRenderKey: BarRenderKey?
    private var wakeObserver: NSObjectProtocol?
    private var wakeRefreshWorkItem: DispatchWorkItem?
    // 菜单栏可因深色壁纸、双屏或全屏而与 App 外观合法地不同，不能用 App 外观覆盖菜单栏。
    // 2026-11-21 起 App 级 effectiveAppearance KVO 取代 5s 轮询 timer：系统深浅色两个方向
    // 切换都会触发同一套对账路径 reconcileBarAppearance，不一致时仅重建不缓存的动态颜色图片，
    // 不切换 isVisible、不钉死绘制外观；深浅切换防重复仍由 renderBarIfThemeChanged 承担。
    private var appAppearanceObs: NSKeyValueObservation?
    // 重置卡使用：进行中防重入；结果未知（网络/5xx）时按类型保留同一幂等 key，重试不重复扣卡
    private var resetUseInFlight = false
    private var pendingResetKeys: [String: GLMPendingResetStore.Entry] = [:]
    private var historyResetAttempts: [String: (token: GLMQuotaCaptureToken, baseline: UUID?, attributable: Bool)] = [:]
    // 自诊断与幂等 key 持久化目录（与 status.json 同目录；key 文件不含任何凭据）
    private static let supportDir = NSHomeDirectory() + "/Library/Application Support/GlmUsage"

    // 幂等 key 变更即落盘：结果未知后即使进程重启，重试仍复用同一 key
    private func persistPendingResetKeys() {
        GLMPendingResetStore.save(pendingResetKeys, dir: Self.supportDir)
    }
    private let popover = NSPopover()
    private let panelController = NSViewController()
    private let panelRoot = GLMPanelStack()
    private let panelScroll = NSScrollView()
    private let panelHeaderSlot = NSView()
    private let panelFooterSlot = NSView()
    private let panelEffect = NSVisualEffectView()
    private let panelBackground = GLMPanelBackground()
    private var backgroundStyle = GLMPanelBackgroundStyle.parse(UserDefaults.standard.string(forKey: GLMPanelBackgroundStyle.defaultsKey))
    private var backgroundObserver: NSObjectProtocol?
    private var updateConfirmation: (tag: String, notes: String)?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    // 悬停显示状态面板（Sources/PanelHover.swift）：panelPresentedByHover 仅在 hover 打开
    // 且未 pin 时为真；点击图标、面板内点击、面板关闭任一者即复位
    private var panelHoverController: PanelHoverController?
    private var panelPresentedByHover = false
    private var panelConfigured = false
    private var previewWindow: NSWindow?
    private weak var activeScroll: NSScrollView?
    private var tokenExpanded = true
    private var expandedModelWindows: Set<Int> = []
    private var mcpExpanded = true
    private var dailyExpanded = true
    private var cycleExpanded = true        // 本周期额度分配卡（credits 三柱图）折叠态
    private var cycleSelectedIndex: Int?    // 周期图选中日；面板重开时归位到最新已过日
    private var updateMessage: String?
    private var updateMessageDismissal: DispatchWorkItem?
    private var updateProgressObserver: NSObjectProtocol?
    private var updateProgressWasActive = false
    private let preview = CommandLine.arguments.contains("--preview") || CommandLine.arguments.contains("--preview-popover") || CommandLine.arguments.contains("--preview-popover-test") || CommandLine.arguments.contains("--preview-daily-test") || CommandLine.arguments.contains("--preview-daily-unavailable") || CommandLine.arguments.contains("--preview-daily-basezero") || CommandLine.arguments.contains("--preview-daily-insufficient") || CommandLine.arguments.contains("--preview-quota-history-test") || CommandLine.arguments.contains("--preview-card-settings-test") || CommandLine.arguments.contains("--preview-connection-test") || CommandLine.arguments.contains("--preview-hover-test") || CommandLine.arguments.contains("--preview-appearance-test") || CommandLine.arguments.contains("--preview-perf-test") || CommandLine.arguments.contains("--preview-updating") || CommandLine.arguments.contains("--preview-updating-install") || Bundle.main.bundleIdentifier == "com.local.glm-usage.preview" || (Bundle.main.object(forInfoDictionaryKey: "GLMPreviewPopover") as? Bool == true)
    private let previewPopover = CommandLine.arguments.contains("--preview-popover") || CommandLine.arguments.contains("--preview-popover-test") || CommandLine.arguments.contains("--preview-daily-test") || CommandLine.arguments.contains("--preview-quota-history-test") || CommandLine.arguments.contains("--preview-card-settings-test") || CommandLine.arguments.contains("--preview-perf-test") || CommandLine.arguments.contains("--preview-hover-test") || (Bundle.main.object(forInfoDictionaryKey: "GLMPreviewPopover") as? Bool == true)
    private var timer: Timer?
    private var updateTimer: Timer?
    private var usage = UsageData()
    private var cycle = 0
    private let refreshGate = RefreshGate()
    private let quotaGate = RefreshGate()
    // 手动额度刷新在飞位（底栏「刷新中…」状态源）：手动触发可能先排队等待在飞自动轮询
    // 完成（RefreshGate.queuedManual），在飞窗口跨多个闸门周期，无法从闸门 busy 位直接
    // 派生（自动轮询同样持有闸门，会误伤「自动不置位」约束），故显式跟踪；
    // manualRefreshReset 为 20s 兜底，网络悬挂时强制清位，按钮不永久卡死。
    private var manualRefreshInFlight = false
    private var manualRefreshReset: DispatchWorkItem?
    // token 统计每 N 个刷新周期拉一次（主循环 10s × 30 = 5 分钟；额度窗口每轮都刷）
    private let tokenEveryCycles = 30
    // 数据过期阈值：额度 10 分钟、token 统计 30 分钟——超过该时长未成功刷新即在 UI 标 ⚠️
    private let quotaStaleAfter: TimeInterval = 600
    private let tokensStaleAfter: TimeInterval = 1800
    // 重置卡/套餐慢通道的过期阈值：慢项 5 分钟一刷，15 分钟（900s）内无成功即视为过期
    private let cardsStaleAfter: TimeInterval = 900
    private var lastAttemptAt = Date()
    private var fiveHourLastOK: Date?
    private var weekLastOK: Date?
    private var tokensTodayLastOK: Date?
    private var tokens7dLastOK: Date?
    private var tokens30dLastOK: Date?
    private var toolsLastOK: Date?
    private var fiveHourCardsLastOK: Date?
    private var weekCardsLastOK: Date?
    private var subscriptionLastOK: Date?
    private var planLevelLastOK: Date?
    private var historyCoordinator: GLMQuotaCycleCoordinator?
    private var historyContext: GLMQuotaHistoryContext?
    private var historySnapshot: GLMQuotaCycleSnapshot?
    private var historyBrowser = GLMQuotaHistoryBrowser()
    private var historyExpanded = true
    private weak var historyCanvasForFocus: GLMQuotaHistoryCanvas?
    private func bindHistoryContext(_ context: GLMQuotaHistoryContext?) {
        guard historyContext != context else { return }
        historyContext = context
        if let context, historyCoordinator != nil {
            historySnapshot = GLMQuotaCycleSnapshot(state: GLMQuotaCycleState(), isVolatile: context.partition == nil,
                                                    isProtected: false, isUnsaved: false, isLoading: true)
        } else { historySnapshot = nil }
        historyBrowser = GLMQuotaHistoryBrowser()
        historyCoordinator?.activate(context)
    }
    private var planCredential: SHA256.Digest?
    private func bindPlanCredential(_ key: String?) {
        let identity = key.map { SHA256.hash(data: Data($0.utf8)) }
        guard identity != planCredential else { return }
        planCredential = identity
        bindHistoryContext(nil)
        usage.subscription = nil; subscriptionLastOK = nil
        usage.level = nil; planLevelLastOK = nil
        usage.accountEmail = nil; usage.accountEmailIsZCode = false
    }
    private func planCredentialMatches(_ key: String) -> Bool {
        guard let current = CredStore.loadApiKey() else { bindPlanCredential(nil); return false }
        bindPlanCredential(current)
        return SHA256.hash(data: Data(key.utf8)) == planCredential
    }
    private var dailyLastOK: Date?
    private var cycleCreditsLastOK: Date?
    // 每日图选中日（面板每 10s 重建后沿用；nil = 用默认最新有记录日，通常为今日）
    private var dailySelectedIndex: Int?
    // 本机模型速度/缓存命中（两卡共享同一份只读统计；跟随慢项刷新节奏，无新定时器/网络请求）。
    // 三个周期窗一次读齐，周期切换不重读；读取失败保留旧快照并置异常态，绝不静默造 0。
    private var localModelStatsToday: GLMLocalModelStats.Snapshot?
    private var localModelStats7d: GLMLocalModelStats.Snapshot?
    private var localModelStats30d: GLMLocalModelStats.Snapshot?
    private var localModelStatsError: String?
    // 两卡周期选择相互独立（默认近 7 天）；会话内记忆、不落盘，对齐「用量情况」状态不持久化的现状
    private var speedStatsPeriod = GLMLocalModelStats.Period.sevenDays
    private var cacheStatsPeriod = GLMLocalModelStats.Period.sevenDays
    // 两卡明细收起/展开（默认展开）；会话内记忆、不落盘，对齐每日图/历史卡现状
    private var speedExpanded = true
    private var cacheExpanded = true
    // 面板九张内容卡的显隐与纵向顺序；preview 进程强制默认基线且不落盘生产偏好
    private var panelLayout = GLMPanelLayout.load()
    private var showingCardSettings = false

    // —— 面板增量渲染（2026-11-21 性能加固）——
    // lastPanelSnapshot：当前树内容的快照基准，buildPanel 结束时刷新；
    // panelDirty：面板关闭期间检测到内容将变化（打开路径据此先重建再显示，保证打开即最新）。
    // 计数器仅供离线 GUI 回归（--preview-perf-test）断言注入观察，不影响行为：
    // panelRebuildCount = 整棵重建次数；panelCardRefreshCounts = 各卡内容(重)建次数。
    private var lastPanelSnapshot: GLMPanelSnapshot?
    private var panelDirty = false
    private(set) var panelRebuildCount = 0
    private var panelCardRefreshCounts: [GLMPanelCardID: Int] = [:]

    private func persistPanelLayout() {
        if !preview { panelLayout.save() }
    }

    private func localStats(for period: GLMLocalModelStats.Period) -> GLMLocalModelStats.Snapshot? {
        switch period {
        case .today: return localModelStatsToday
        case .sevenDays: return localModelStats7d
        case .thirtyDays: return localModelStats30d
        }
    }

    /// 本机速度/缓存统计刷新：只读 `~/.zcode/cli/db/db.sqlite`（三个周期共用一次只读连接，
    /// 一次窗口一条分组 SQL 同时产出两卡数据），不联网、不碰凭据。挂在 performRefresh(tokens:)
    /// 既有节奏（启动 + 每 5 分钟 + 手动全量），后台队列执行后回主线程重建面板；不新增定时器。
    /// 失败保留旧快照并置异常态。
    private func refreshLocalModelStats() {
        DispatchQueue.global().async { [weak self] in
            let calendar = Calendar.current
            let now = Date()
            var results: [GLMLocalModelStats.Period: GLMLocalModelStats.Snapshot] = [:]
            var failed = false
            do {
                results = try GLMLocalModelStats.loadAll(now: now, calendar: calendar)
            } catch {
                failed = true
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if failed {
                    self.localModelStatsError = "本机数据读取失败"
                } else {
                    self.localModelStatsToday = results[.today]
                    self.localModelStats7d = results[.sevenDays]
                    self.localModelStats30d = results[.thirtyDays]
                    self.localModelStatsError = nil
                }
                self.rebuildPanel()
            }
        }
    }

    @objc private func onSpeedPeriod(_ sender: NSButton) {
        guard let period = GLMLocalModelStats.Period(rawValue: sender.tag), speedStatsPeriod != period else { return }
        speedStatsPeriod = period
        rebuildPanel(force: true)
    }

    @objc private func onCachePeriod(_ sender: NSButton) {
        guard let period = GLMLocalModelStats.Period(rawValue: sender.tag), cacheStatsPeriod != period else { return }
        cacheStatsPeriod = period
        rebuildPanel(force: true)
    }

    @objc private func toggleSpeed() { speedExpanded.toggle(); rebuildPanel(force: true) }
    @objc private func toggleCache() { cacheExpanded.toggle(); rebuildPanel(force: true) }

    /// 纯代码启动的 .accessory 应用没有 MainMenu.nib，系统不会自动装配 Edit 菜单；
    /// 缺少 Edit 菜单会导致「连接设置」等原生弹窗中的输入框无法响应 ⌘V / ⌘C / ⌘X / ⌘A / ⌘Z / ⇧⌘Z。
    /// 此处只注册标准编辑快捷键，不放 ⌘Q，保留 GLMPanelRootView 对面板内 ⌘Q 的精确控制。
    static func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu(title: "GlmUsage")
        main.addItem(appItem)

        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.makeMainMenu()
        // 恢复上次「结果未知」遗留的幂等 key：跨重启防重复扣卡
        if !preview {
            pendingResetKeys = GLMPendingResetStore.load(dir: Self.supportDir)
            historyCoordinator = GLMQuotaCycleCoordinator(root: URL(fileURLWithPath: Self.supportDir, isDirectory: true).appendingPathComponent("quota-history", isDirectory: true)) { [weak self] snapshot in
                guard let self = self else { return }
                self.historySnapshot = snapshot
                self.rebuildPanel()
            }
        }
        if preview, let argument = CommandLine.arguments.first(where: { $0.hasPrefix("--preview-background=") }) {
            backgroundStyle = GLMPanelBackgroundStyle.parse(String(argument.dropFirst("--preview-background=".count)))
        }
        if preview && CommandLine.arguments.contains("--preview-update-notes") {
            updateConfirmation = ("v99.0.0", "## 新增\n- 面板背景可自由切换\n\n## 优化\n- 更新前可查看本次变化")
        }
        backgroundObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.applyBackgroundStyle() }
        NSLog("[GlmUsage] launched, creating status item")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.isVisible = true
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        popover.behavior = .transient
        popover.delegate = self
        popover.animates = false
        // 仅离线 GUI 回归进程：改用 applicationDefined，避免测试期间的真实鼠标点击
        // （用户正在用机）把 transient Popover 关掉造成几何断言误报；生产与普通预览不变
        if CommandLine.arguments.contains("--preview-popover-test") || CommandLine.arguments.contains("--preview-daily-test") || CommandLine.arguments.contains("--preview-quota-history-test") || CommandLine.arguments.contains("--preview-card-settings-test") || CommandLine.arguments.contains("--preview-perf-test") || CommandLine.arguments.contains("--preview-hover-test") {
            popover.behavior = .applicationDefined
        }
        // 悬停显示状态面板（Sources/PanelHover.swift）：驻留 0.2s 开、离组 0.30s 收、首次点击 pin。
        // preview 进程仅在 --preview-hover-test 启用，其余 GUI 回归不受真实鼠标驻留干扰
        panelHoverController = PanelHoverController(iconView: statusItem.button)
        if let hover = panelHoverController {
            hover.isPanelShown = { [weak self] in self?.popover.isShown ?? false }
            hover.presentedByHover = { [weak self] in self?.panelPresentedByHover ?? false }
            hover.statusItemFrame = { [weak self] in self?.statusItemButtonScreenFrame() }
            hover.panelFrame = { [weak self] in self?.panelController.view.window?.frame }
            hover.panelView = { [weak self] in self?.panelController.view }
            hover.performShow = { [weak self] in self?.openPanel(byHover: true) }
            hover.performHide = { [weak self] in self?.popover.performClose(nil) }
            let enabled = preview
                ? CommandLine.arguments.contains("--preview-hover-test")
                : GLMPanelHoverPreference.load()
            if enabled { hover.setEnabled(true) }
        }
        if preview {
            if CommandLine.arguments.contains("--preview-dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
            // 几何测试需保留展开模型所需的高度余量；每日图交互由独立测试覆盖。
            if CommandLine.arguments.contains("--preview-popover-test") { dailyExpanded = false; historyExpanded = false }
            if CommandLine.arguments.contains("--preview-quota-history-test") { try? FileManager.default.removeItem(atPath: "/tmp/glm_quota_history_test_result.txt") }
            if CommandLine.arguments.contains("--preview-appearance-test") { try? FileManager.default.removeItem(atPath: "/tmp/glm_appearance_test_result.txt") }
            installPreviewData()
            // 卡片设置回归的基线必须是默认布局：忽略生产 UserDefaults 里可能存在的自定义顺序
            panelLayout = .default
            // popover 几何回归的逐项开/收以 7 卡时代的固定高度为前提（每步都保持在非截断区）；
            // 9 卡基线会顶到屏幕高度上限，让窗口高度差恒为 0。该模式隐藏两张新卡保持原有几何
            // 前提，两卡的渲染与显隐/排序由 --preview-card-settings-test 在默认 9 卡基线覆盖。
            if CommandLine.arguments.contains("--preview-popover-test") {
                panelLayout.setVisible(false, for: .speed)
                panelLayout.setVisible(false, for: .cache)
            }
            rebuildPanel()
            statusItem.button?.title = "GLM 预览"
            if previewPopover && CommandLine.arguments.contains("--preview-popover-ui") {
                let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 60), styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.title = "GLM 弹出层测试"
                window.isReleasedWhenClosed = false
                let openButton = NSButton(title: "开合菜单栏预览", target: self, action: #selector(togglePanel))
                openButton.frame = NSRect(x: 60, y: 14, width: 180, height: 32)
                window.contentView?.addSubview(openButton)
                previewWindow = window
                window.makeKeyAndOrderFront(nil)
            }
            if !previewPopover {
                previewWindow?.center()
                previewWindow?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            if CommandLine.arguments.contains("--preview-auto-open") || CommandLine.arguments.contains("--preview-popover-test") || CommandLine.arguments.contains("--preview-daily-test") || CommandLine.arguments.contains("--preview-quota-history-test") || CommandLine.arguments.contains("--preview-card-settings-test") || CommandLine.arguments.contains("--preview-perf-test") || CommandLine.arguments.contains("--preview-hover-test") || (Bundle.main.object(forInfoDictionaryKey: "GLMPreviewPopover") as? Bool == true) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self = self else { return }
                    self.togglePanel()
                    if CommandLine.arguments.contains("--preview-popover-test") {
                        // 等初始 Popover 布局稳定后再量高，避免把打开时的尺寸校正算成展开明细。
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.testPreviewPopover() }
                    }
                    if CommandLine.arguments.contains("--preview-daily-test") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.testDailyInteraction() }
                    }
                    if CommandLine.arguments.contains("--preview-quota-history-test") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.testHistoryInteraction() }
                    }
                    if CommandLine.arguments.contains("--preview-card-settings-test") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.testCardSettings() }
                    }
                    if CommandLine.arguments.contains("--preview-perf-test") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.testPreviewPanelPerf() }
                    }
                    if CommandLine.arguments.contains("--preview-hover-test") {
                        // 必须用 Timer 而非 dispatch 调度：本块处于 didFinishLaunching 的主队列
                        // drain 链中，测试内的 RunLoop.run(until:) 嵌套运行不会服务被外层
                        // dispatch 块占住（latch）的主队列，asyncAfter 的 show/hide 定时会饿死；
                        // Timer 是 run loop callout，嵌套 run 期间主队列空闲、定时可正常触发
                        let hoverTimer = Timer(timeInterval: 0.8, repeats: false) { [weak self] _ in
                            self?.testHoverPresentation()
                        }
                        RunLoop.main.add(hoverTimer, forMode: .default)
                    }
                }
            }
            if CommandLine.arguments.contains("--preview-update-test") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.testUpdatePreview() }
            }
            if CommandLine.arguments.contains("--preview-connection-test") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.testConnectionPresentation() }
            }
            if CommandLine.arguments.contains("--preview-appearance-test") {
                // 外观观察回归：接上与生产一致的按钮 + App 双 KVO，程序化翻转外观验证两个方向
                attachBarAppearanceObserver()
                attachAppAppearanceObserver()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.testAppearanceObservation() }
            }
            if let i = CommandLine.arguments.firstIndex(of: "--preview-screenshot"), CommandLine.arguments.count > i + 1 {
                let shotPath = CommandLine.arguments[i + 1]
                fputs("GLM preview screenshot: scheduled\n", stderr)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                    fputs("GLM preview screenshot: fired\n", stderr)
                    guard let view = self?.previewWindow?.contentView else {
                        fputs("GLM preview screenshot: FAIL no preview window\n", stderr); exit(1)
                    }
                    view.layoutSubtreeIfNeeded()
                    if let image = view.bitmapImageRepForCachingDisplay(in: view.bounds), image.pixelsWide > 0 {
                        view.cacheDisplay(in: view.bounds, to: image)
                        if let data = image.representation(using: .png, properties: [:]), !data.isEmpty {
                            do { try data.write(to: URL(fileURLWithPath: shotPath), options: .atomic); print("GLM preview screenshot: wrote \(shotPath)"); exit(0) }
                            catch { fputs("GLM preview screenshot: FAIL write \(error)\n", stderr); exit(1) }
                        }
                    }
                    fputs("GLM preview screenshot: FAIL render bounds=\(view.bounds)\n", stderr); exit(1)
                }
            }
            return
        }
        // 上次开关切换受控重启 helper 的失败回执：消费一次并提示（不静默），
        // 成功路径不产生回执文件，启动时无额外开销
        if let helperMessage = GLMLaunchAgent.consumeResultLog() {
            setUpdateMessage(helperMessage, dismissAfter: 10)
        }
        // 开机自启默认开启（用户决策 2026-11-22）：仅当用户从未显式选择且无 plist 时
        // 静默写入偏好，不 bootstrap——当前实例已在运行，bootstrap 会拉起第二实例造成
        // 菜单栏图标叠位；下次登录由 launchd 接管，更新时 update.sh 按偏好 bootstrap。
        // 显式关闭过的用户（存在选择标记）永不被静默重新开启。
        if GLMLaunchAgent.shouldAutoEnableOnLaunch(
            preview: preview,
            explicitChoiceRecorded: UserDefaults.standard.object(forKey: GLMLaunchAgent.explicitChoiceDefaultsKey) != nil,
            plistExists: isLoginItemEnabled()) {
            writeLaunchAgentPlist(executablePath: Bundle.main.executablePath ?? "")
        }
        rebuildPanel()
        renderBar()
        // 面板内更新进度：状态翻转时重建面板（按钮↔进度行），进度百分比由进度行自刷；
        // 菜单栏 toolTip 同步更新状态，面板关闭时更新也在后台继续
        updateProgressObserver = NotificationCenter.default.addObserver(
            forName: UpdateProgressController.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.updateProgressDidChange() }
        // 状态栏底色变化（全屏进出/深浅模式切换）时立即按新外观重画两行余量，不再等下一次数据刷新；
        // 仅在明暗主题实际变化时执行（setImage 会再次触发 KVO，不去重会形成重画循环）。
        // 菜单栏按钮 + App 级 effectiveAppearance 双 KVO 取代旧 5s 轮询 timer（2026-11-21），
        // 系统深浅色两个方向切换都进入同一套对账路径 reconcileBarAppearance
        attachBarAppearanceObserver()
        attachAppAppearanceObserver()
        // Startup and polling stay non-interactive. Only an explicit repair/settings click
        // may open a Keychain authorization dialog; a locked item must not stall the menu bar.
        refresh(tokens: true)
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.cycle += 1
            self.refresh(tokens: GLMRefreshSchedule.slowItemsDue(cycle: self.cycle,
                every: self.tokenEveryCycles, manual: false))
        }
        // 显式容差让系统合并定时器唤醒（Apple 节能指南建议 ≥间隔 10%；10s → 3s）
        timer?.tolerance = 3
        // 休眠唤醒补偿刷新：取消未触发的旧任务，延迟 2.5s 等网络恢复后触发全量刷新
        // （走既有 RefreshGate 去重，不强置 manualRefreshInFlight）
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.scheduleWakeRefresh()
        }
        // 更新检查：启动 20 秒后首查（避开启动网络高峰），此后每 30 分钟；
        // 打开菜单也会触发一次（同一 interval 节流，不增加请求频率）
        updateTimer = Timer.scheduledTimer(withTimeInterval: UpdateCheck.interval, repeats: true) { [weak self] _ in
            self?.checkForUpdate()
        }
        updateTimer?.tolerance = 60
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.checkForUpdate() }
    }

    private func scheduleWakeRefresh() {
        wakeRefreshWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.wakeRefreshWorkItem = nil
            self.refresh(tokens: true)
        }
        wakeRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    // 退出前清理定时器、观察者与唤醒延迟任务，并等 status.json 待写快照排空：
    // 同步写盘时代「最后一次状态落盘」的行为保持不变（有界等待，写盘卡住最多 2s，不拖死退出）
    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate(); timer = nil
        updateTimer?.invalidate(); updateTimer = nil
        statusItemAppearanceObs = nil
        appAppearanceObs = nil
        wakeRefreshWorkItem?.cancel()
        wakeRefreshWorkItem = nil
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            wakeObserver = nil
        }
        if let observer = backgroundObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            backgroundObserver = nil
        }
        if let observer = updateProgressObserver {
            NotificationCenter.default.removeObserver(observer)
            updateProgressObserver = nil
        }
        _ = statusWriter.waitForIdle(timeout: 2)
    }

    // 拉取数据
    private func refresh(tokens: Bool, manual: Bool = false) {
        GLMRefreshDispatch.start(slowDue: tokens || manual, quota: { refreshQuota(manual: manual) }, slow: {
            guard refreshGate.begin(manual: manual) else { return }
            performRefresh(tokens: true)
        })
    }

    private func refreshQuota(manual: Bool) {
        guard quotaGate.begin(manual: manual) else {
            // 闸门被占（在飞的可能只是自动轮询）：手动请求进入排队，在飞位即刻生效反馈「刷新中…」
            if manual { setManualRefreshInFlight(true) }
            return
        }
        if manual { setManualRefreshInFlight(true) }
        performQuotaRefresh()
    }

    /// 手动刷新在飞位翻转：置位即重建面板呈现「刷新中…」，重入时先 cancel 旧兜底再重新武装
    private func setManualRefreshInFlight(_ active: Bool) {
        manualRefreshReset?.cancel()
        manualRefreshReset = nil
        let changed = manualRefreshInFlight != active
        manualRefreshInFlight = active
        if active {
            let reset = DispatchWorkItem { [weak self] in
                guard let self, self.manualRefreshInFlight else { return }
                self.manualRefreshInFlight = false
                self.updateUI()
            }
            manualRefreshReset = reset
            DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: reset)
        }
        if changed { updateUI() }
    }

    private func performQuotaRefresh() {
        lastAttemptAt = Date()
        let credential = CredStore.loadPlanCredentialTyped()
        bindPlanCredential(credential.key)
        bindHistoryContext(credential.context)
        guard let key = credential.key else {
            var failed = UsageData()
            failed.fiveHourError = credential.error; failed.weekError = failed.fiveHourError
            failed.quotaError = failed.fiveHourError
            finishQuota(failed)
            return
        }
        let savedConnection = CredStore.isSavedKeyActive
        let startedAt = Date()
        let historyToken = historyCoordinator?.capture(requestStartedAt: startedAt)
        Fetcher.fetchQuota(apiKey: key, rawKey: savedConnection) { [weak self] data in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let current = CredStore.loadPlanCredentialTyped()
                self.bindPlanCredential(current.key)
                self.bindHistoryContext(current.context)
                guard current.key.map({ SHA256.hash(data: Data($0.utf8)) }) == SHA256.hash(data: Data(key.utf8)),
                      current.context == credential.context, savedConnection == CredStore.isSavedKeyActive else {
                    self.updateUI()
                    if self.quotaGate.finish() { self.performQuotaRefresh() }
                    else { self.refreshQuota(manual: true) }
                    return
                }
                if let historyToken, let observation = GLMHistoryAdapter.observation(data, requestStartedAt: startedAt, observedAt: Date()) {
                    self.historyCoordinator?.observe(observation, token: historyToken)
                }
                self.finishQuota(data)
            }
        }
    }

    /// 每日 credits（周期分配图数据源）挂在额度快刷路径、自带 5 分钟节流。原慢项拉取依赖
    /// 拉取时刻的内存 week——启动时慢项与 quota 并发，week 未就绪会静默跳过（days 0 且无
    /// 错误，2026-11-13 诊断），菜单栏/面板最长 5 分钟缺实际柱；改挂 quota 应用点后启动
    /// 首次快刷（~10s）即拉到。手动刷新/数据缺失时绕过节流立即拉。
    private var lastDailyCreditsFetch: Date?
    private var forceDailyCreditsNext = false
    private func fetchDailyCreditsIfDue() {
        guard let reset = usage.week?.reset else { return }
        let now = Date()
        let force = forceDailyCreditsNext || usage.dailyCredits == nil
        if !force, let last = lastDailyCreditsFetch, now.timeIntervalSince(last) < 300 { return }
        forceDailyCreditsNext = false
        lastDailyCreditsFetch = now
        let credential = CredStore.loadPlanCredentialTyped()
        guard let key = credential.key else { return }
        let savedConnection = CredStore.isSavedKeyActive
        let cal = Calendar.current
        let from = cal.date(byAdding: .day, value: -7, to: cal.startOfDay(for: reset)) ?? reset
        let to = cal.startOfDay(for: reset).addingTimeInterval(86_399)
        Fetcher.fetchDailyCredits(apiKey: key, from: from, to: to, rawKey: savedConnection) { [weak self] r, err in
            DispatchQueue.main.async {
                guard let self = self, self.planCredentialMatches(key) else { return }
                let applied = GLMFreshness.apply(fresh: r, failure: r == nil ? (err ?? "no data") : nil,
                                                 old: self.usage.dailyCredits, oldLastOK: self.cycleCreditsLastOK,
                                                 oldError: self.usage.dailyCreditsError, now: Date())
                self.usage.dailyCredits = applied.value
                self.cycleCreditsLastOK = applied.lastOK
                self.usage.dailyCreditsError = applied.error
                self.renderBar()
                self.rebuildPanel()
            }
        }
    }

    private func finishQuota(_ fresh: UsageData) {
        applyQuota(fresh)
        if quotaGate.finish() { performQuotaRefresh() }
        else { setManualRefreshInFlight(false) }   // 闸门真正释放才清位；排队的手动刷新接手后仍在飞
    }

    private func applyQuota(_ fresh: UsageData) {
        let now = Date()
        let five = GLMFreshness.apply(fresh: fresh.fiveHour, failure: fresh.fiveHourError,
            old: usage.fiveHour, oldLastOK: fiveHourLastOK, oldError: usage.fiveHourError, now: now)
        usage.fiveHour = five.value; fiveHourLastOK = five.lastOK; usage.fiveHourError = five.error
        if fresh.fiveHour != nil { usage.fiveHourWarning = fresh.fiveHourWarning }
        let week = GLMFreshness.apply(fresh: fresh.week, failure: fresh.weekError,
            old: usage.week, oldLastOK: weekLastOK, oldError: usage.weekError, now: now)
        usage.week = week.value; weekLastOK = week.lastOK; usage.weekError = week.error
        if fresh.week != nil { usage.weekWarning = fresh.weekWarning }
        if fresh.fiveHour != nil || fresh.week != nil { usage.quotaError = nil }
        else if let error = fresh.quotaError { usage.quotaError = error }
        if fresh.quotaError == nil {
            usage.level = fresh.level
            planLevelLastOK = now
        }
        fetchDailyCreditsIfDue()
        updateUI()
    }

    private func performRefresh(tokens: Bool) {
        // 本机速度/缓存统计：只读本地库、无凭据依赖，放在凭据守卫之前以保证无连接时也有数据；
        // 后台执行、异步回主线程重建面板，不参与刷新门（无网络语义，见 refreshLocalModelStats 注释）
        refreshLocalModelStats()
        let credential = CredStore.loadPlanCredential()
        bindPlanCredential(credential.key)
        guard let key = credential.key else {
            var failed = UsageData()
            let error = credential.error
            failed.quotaError = error
            failed.fiveHourError = error
            failed.weekError = error
            if tokens {
                failed.tokensTodayError = error
                failed.tokens7dError = error
                failed.tokens30dError = error
                failed.dailyTokensError = error
                failed.dailyCreditsError = error
                failed.toolsError = error
                failed.fiveHourCardsError = error
                failed.weekCardsError = error
                failed.resetCardsError = error
                failed.subscriptionError = error
            }
            finishRefresh(failed, tokens: tokens)
            return
        }
        let savedConnection = CredStore.isSavedKeyActive
        let accumulator = RefreshAccumulator()
        let group = DispatchGroup()

        if tokens {
            let now = Date()
            let dayStart = Calendar.current.startOfDay(for: now)
            let windows: [(label: Int, from: Date, to: Date)] = [
                (0, dayStart, now),
                (1, now.addingTimeInterval(-7 * 86400), now),
                (2, now.addingTimeInterval(-30 * 86400), now)
            ]
            // Start Plan 本机赠送用量：单次读取 30 天窗口快照，三个周期网络回调复用合并，
            // 避免每轮慢刷新重复扫 3 次 SQLite；读失败时传 nil 降级为服务端统计。
            let externalKey = ProcessInfo.processInfo.environment[CredStore.envKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let shouldIncludeLocal = !savedConnection && externalKey?.isEmpty != false
            let localLoadGroup = DispatchGroup()
            var preloadedStartPlan: GLMStartPlanUsage.Snapshot?
            if shouldIncludeLocal {
                let thirtyStart = windows[2].from
                localLoadGroup.enter()
                DispatchQueue.global().async {
                    preloadedStartPlan = try? GLMStartPlanUsage.load(from: thirtyStart, to: now)
                    localLoadGroup.leave()
                }
            }
            let localProvider: (() -> GLMStartPlanUsage.Snapshot?)? = shouldIncludeLocal ? {
                localLoadGroup.wait()
                return preloadedStartPlan
            } : nil
            let wg = DispatchGroup()
            for w in windows {
                wg.enter()
                Fetcher.fetchModelUsage(apiKey: key, from: w.from, to: w.to, includeLocal: !savedConnection,
                                        rawKey: savedConnection, parseDaily: w.label == 2,
                                        preloadedLocal: localProvider) { r, daily, dailyFailed, err in
                    accumulator.update { current in
                        switch w.label {
                        case 0:
                            current.tokensToday = r
                            current.tokensTodayError = r == nil ? (err ?? "no data") : nil
                        case 1:
                            current.tokens7d = r
                            current.tokens7dError = r == nil ? (err ?? "no data") : nil
                        default:
                            current.tokens30d = r
                            current.tokens30dError = r == nil ? (err ?? "no data") : nil
                        }
                        // 每日桶只来自 30 天窗（复用同一响应，不新增请求）。
                        // Gate 关闭 → 空态（非错误）；Gate 开但解析失败 → 标记失败保留旧值
                        // （界面给简短「待更新」，不显示技术细节）；请求失败 → 同样保留旧值。
                        if w.label == 2 {
                            current.dailyTokens = daily
                            if r == nil {
                                current.dailyTokensError = err ?? "no data"
                            } else if dailyFailed {
                                current.dailyTokensError = "每日数据解析失败"
                            } else {
                                current.dailyTokensError = nil
                            }
                        }
                    }
                    wg.leave()
                }
            }
            // 头部可选邮箱：读现有凭据库（本地文件、无网络），不可得 → nil → 整行隐藏。
            // 双保险：本方法在 preview 下不会被调用（启动即 return），此处再显式断开
            // 预览路径与凭据读取的关联，防止未来重构把凭据读取带进假数据预览。
            let accountEmail = preview ? nil : (savedConnection ? CredStore.loadZCodeAccountEmail() : CredStore.loadAccountEmail())
            let previousEmail = usage.accountEmailIsZCode ? nil : usage.accountEmail
            accumulator.update { current in
                // 独立 ZCode 身份不缓存旧值，登出或切换账号后不可继续展示上次邮箱。
                current.accountEmail = savedConnection ? accountEmail : (accountEmail ?? previousEmail)
                current.accountEmailIsZCode = savedConnection && accountEmail != nil
            }
            wg.enter()
            Fetcher.fetchToolUsage(apiKey: key, from: now.addingTimeInterval(-30 * 86400), to: now, rawKey: savedConnection) { r, err in
                accumulator.update { current in
                    current.tools30d = r
                    current.toolsError = r == nil ? (err ?? "no data") : nil
                }
                wg.leave()
            }
            // 重置卡（额度重置卡）：ZCode 登录态 token 缺失/过期/待授权时优雅降级为错误提示；
            // 与「套餐连接」相互独立——连接的 API Key 供监控接口，登录态 token 供重置卡
            let resetCredential = CredStore.loadResetCredential()
            if let (jwt, maas) = resetCredential.tokens {
                wg.enter()
                Fetcher.fetchResetCards(jwt: jwt, maas: maas) { r in
                    accumulator.update { current in
                        current.resetCards = ResetCards(fiveHour: r.fiveHour, week: r.week)
                        current.fiveHourCardsError = r.fiveHourError
                        current.weekCardsError = r.weekError
                        let errors = [r.fiveHourError, r.weekError].compactMap { $0 }
                        current.resetCardsError = errors.isEmpty ? nil : errors.joined(separator: "; ")
                    }
                    wg.leave()
                }
            } else {
                accumulator.update { current in
                    let error = resetCredential.error
                    current.fiveHourCardsError = error
                    current.weekCardsError = error
                    current.resetCardsError = error
                }
            }
            // 套餐到期（与重置卡同周期刷新）
            wg.enter()
            Fetcher.fetchSubscription(apiKey: key) { r, err in
                accumulator.update { current in
                    current.subscription = r
                    current.subscriptionSucceeded = err == nil
                    current.subscriptionError = err
                }
                wg.leave()
            }
            // 每日 credits（本周期额度分配图）已改挂额度快刷路径（fetchDailyCreditsIfDue，
            // 见 finishQuota 前）：慢项此处曾因 week 未就绪在启动竞态下静默跳过
            group.enter()
            wg.notify(queue: .global()) { group.leave() }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            guard self.planCredentialMatches(key) && savedConnection == CredStore.isSavedKeyActive else {
                self.updateUI()
                if self.refreshGate.finish() { self.performRefresh(tokens: true) }
                else { self.refresh(tokens: true, manual: true) }
                return
            }
            self.finishRefresh(accumulator.snapshot(), tokens: tokens)
        }
    }

    private func finishRefresh(_ fresh: UsageData, tokens: Bool) {
        let now = Date()
        if tokens {
            let today = GLMFreshness.apply(fresh: fresh.tokensToday, failure: fresh.tokensTodayError,
                old: usage.tokensToday, oldLastOK: tokensTodayLastOK, oldError: usage.tokensTodayError, now: now)
            usage.tokensToday = today.value; tokensTodayLastOK = today.lastOK; usage.tokensTodayError = today.error
            let seven = GLMFreshness.apply(fresh: fresh.tokens7d, failure: fresh.tokens7dError,
                old: usage.tokens7d, oldLastOK: tokens7dLastOK, oldError: usage.tokens7dError, now: now)
            usage.tokens7d = seven.value; tokens7dLastOK = seven.lastOK; usage.tokens7dError = seven.error
            let thirty = GLMFreshness.apply(fresh: fresh.tokens30d, failure: fresh.tokens30dError,
                old: usage.tokens30d, oldLastOK: tokens30dLastOK, oldError: usage.tokens30dError, now: now)
            usage.tokens30d = thirty.value; tokens30dLastOK = thirty.lastOK; usage.tokens30dError = thirty.error
            let tools = GLMFreshness.apply(fresh: fresh.tools30d, failure: fresh.toolsError,
                old: usage.tools30d, oldLastOK: toolsLastOK, oldError: usage.toolsError, now: now)
            usage.tools30d = tools.value; toolsLastOK = tools.lastOK; usage.toolsError = tools.error

            // 每日桶：失败保留旧值（不显示技术错误行）；结果未知时沿用上次图表
            let daily = GLMFreshness.apply(fresh: fresh.dailyTokens, failure: fresh.dailyTokensError,
                old: usage.dailyTokens, oldLastOK: dailyLastOK, oldError: usage.dailyTokensError, now: now)
            usage.dailyTokens = daily.value; dailyLastOK = daily.lastOK; usage.dailyTokensError = daily.error
            // 每日 credits：失败保留旧值（周期图标注「待更新」）
            let cycleCredits = GLMFreshness.apply(fresh: fresh.dailyCredits, failure: fresh.dailyCreditsError,
                old: usage.dailyCredits, oldLastOK: cycleCreditsLastOK, oldError: usage.dailyCreditsError, now: now)
            usage.dailyCredits = cycleCredits.value; cycleCreditsLastOK = cycleCredits.lastOK; usage.dailyCreditsError = cycleCredits.error
            // 头部可选邮箱（本地凭据读取结果，无网络语义；nil → 隐藏整行）
            usage.accountEmail = fresh.accountEmail
            usage.accountEmailIsZCode = fresh.accountEmailIsZCode

            let hasCardBatch = fresh.resetCards != nil
            let fiveCards = GLMFreshness.apply(fresh: fresh.resetCards?.fiveHour, failure: fresh.fiveHourCardsError,
                old: usage.resetCards?.fiveHour, oldLastOK: fiveHourCardsLastOK, oldError: usage.fiveHourCardsError, now: now)
            let weekCards = GLMFreshness.apply(fresh: fresh.resetCards?.week, failure: fresh.weekCardsError,
                old: usage.resetCards?.week, oldLastOK: weekCardsLastOK, oldError: usage.weekCardsError, now: now)
            fiveHourCardsLastOK = fiveCards.lastOK; weekCardsLastOK = weekCards.lastOK
            usage.fiveHourCardsError = fiveCards.error; usage.weekCardsError = weekCards.error
            if hasCardBatch || usage.resetCards != nil {
                usage.resetCards = ResetCards(fiveHour: fiveCards.value, week: weekCards.value)
            }
            if let error = fresh.resetCardsError { usage.resetCardsError = error }
            else if fresh.resetCards != nil { usage.resetCardsError = nil }

            let subscription = GLMSubscriptionFreshness.apply(fresh: fresh.subscription, succeeded: fresh.subscriptionSucceeded,
                failure: fresh.subscriptionError, old: usage.subscription, oldLastOK: subscriptionLastOK,
                oldError: usage.subscriptionError, now: now)
            usage.subscription = subscription.0; subscriptionLastOK = subscription.1; usage.subscriptionError = subscription.2
        }

        let tokenErrors = [usage.tokensTodayError, usage.tokens7dError, usage.tokens30dError, usage.toolsError]
            .compactMap { $0 }
        usage.tokensError = tokenErrors.isEmpty ? nil : tokenErrors.joined(separator: "; ")
        updateUI()
        if refreshGate.finish() { performRefresh(tokens: true) }
    }

    /// 菜单栏图标 + 面板的统一渲染入口（每次数据合并后调用）
    private func updateUI() {
        renderBar()
        rebuildPanel()
    }

    // 过期判定：距最后成功超过阈值即过期；有数据但 lastOK 为 nil（异常情况）也视为过期。
    // 无数据不算过期——菜单里本就显示"暂无数据"，无需再标注。
    private func isStale(_ lastOK: Date?, hasData: Bool, after: TimeInterval) -> Bool {
        GLMFreshness.isStale(lastSuccess: lastOK, hasData: hasData, now: Date(), after: after)
    }
    private var fiveHourStale: Bool { isStale(fiveHourLastOK, hasData: usage.fiveHour != nil, after: quotaStaleAfter) }
    private var weekStale: Bool { isStale(weekLastOK, hasData: usage.week != nil, after: quotaStaleAfter) }
    private var tokensTodayStale: Bool { isStale(tokensTodayLastOK, hasData: usage.tokensToday != nil, after: tokensStaleAfter) }
    private var tokens7dStale: Bool { isStale(tokens7dLastOK, hasData: usage.tokens7d != nil, after: tokensStaleAfter) }
    private var tokens30dStale: Bool { isStale(tokens30dLastOK, hasData: usage.tokens30d != nil, after: tokensStaleAfter) }
    private var toolsStale: Bool { isStale(toolsLastOK, hasData: usage.tools30d != nil, after: tokensStaleAfter) }
    private var fiveHourCardsStale: Bool {
        isStale(fiveHourCardsLastOK, hasData: usage.resetCards?.fiveHour != nil, after: cardsStaleAfter)
    }
    private var weekCardsStale: Bool {
        isStale(weekCardsLastOK, hasData: usage.resetCards?.week != nil, after: cardsStaleAfter)
    }
    private var subscriptionStale: Bool {
        isStale(subscriptionLastOK, hasData: usage.subscription != nil, after: cardsStaleAfter)
    }
    // 每日桶：与慢项同节奏刷新；超过 30 分钟未成功视为过期（仅用于简短「待更新」提示）
    private var dailyStale: Bool {
        isStale(dailyLastOK, hasData: usage.dailyTokens != nil, after: tokensStaleAfter)
    }
    // 每日 credits：与每日桶同口径
    private var cycleCreditsStale: Bool {
        isStale(cycleCreditsLastOK, hasData: usage.dailyCredits != nil, after: tokensStaleAfter)
    }

    private func attachBarAppearanceObserver() {
        statusItemAppearanceObs = statusItem.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.renderBarIfThemeChanged() }
        }
    }

    /// App 级 effectiveAppearance KVO（取代旧 5s 轮询 timer）：系统深浅色切换、App 外观覆盖
    /// 变化都会触发；处理路径与轮询完全一致（reconcileBarAppearance）。
    private func attachAppAppearanceObserver() {
        appAppearanceObs = NSApp.observe(\.effectiveAppearance, options: []) { [weak self] _, _ in
            DispatchQueue.main.async { self?.reconcileBarAppearance() }
        }
    }

    private func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// 外观不一致既可能是按钮粘滞，也可能是深色壁纸或双屏的正常状态。
    /// 因此只重建不缓存的动态颜色图片，让实际菜单栏绘制上下文决定颜色。
    private func reconcileBarAppearance() {
        guard let button = statusItem?.button else { return }
        let appDark = isDark(NSApp.effectiveAppearance)
        let buttonDark = isDark(button.effectiveAppearance)
        if buttonDark != appDark {
            renderBar(force: true)
        } else {
            renderBarIfThemeChanged()
        }
    }

    /// 仅当按钮解析出的明暗主题与上次渲染快照不同时才重画（防止 setImage↔KVO 循环）。
    private func renderBarIfThemeChanged() {
        guard let button = statusItem?.button else { return }
        let dark = isDark(button.effectiveAppearance)
        guard dark != barThemeDark else { return }
        renderBar()
    }

    // 菜单栏显示：5H / 7D 两行堆叠（显示余额）；峰谷/过期 emoji 作为 badge 向左突出，正文列保持对齐
    // （⚠️ 放在峰谷 emoji 之后，不影响 Peak 判定；token 组无菜单栏行，仅在下拉菜单标注）
    /// 进度行自己刷新文本与百分比；这里只在「进行中」状态翻转时重建面板（按钮↔进度行），
    /// 并刷新菜单栏 toolTip。失败时面板若开着，额外给一条可重试的提示。
    private func updateProgressDidChange() {
        let active = UpdateProgressController.shared.isActive
        if active != updateProgressWasActive {
            updateProgressWasActive = active
            rebuildPanel(force: true)   // 按钮↔进度行是结构变化，不走快照短路
            if !active, UpdateProgressController.shared.phase == .failed {
                setUpdateMessage("更新失败，详见弹窗提示", dismissAfter: 8)
            }
        }
        renderBar()
    }

    private func renderBar(force: Bool = false) {
        let peak = Peak.evaluate()
        let fiveRemaining = usage.fiveHour?.usedRemainingRatio
        let weekRemaining = usage.week?.usedRemainingRatio
        let marks1 = [peak.emoji, fiveHourStale ? "⚠️" : nil].compactMap { $0 }
        let marks2: [String] = weekStale ? ["⚠️"] : []
        let line1 = StackImage.Line(badge: marks1.joined(), label: "5H",
                                    value: Fmt.pct(fiveRemaining), remaining: fiveRemaining)
        let line2 = StackImage.Line(badge: marks2.joined(), label: "7D",
                                    value: Fmt.pct(weekRemaining), remaining: weekRemaining)
        let appearance = statusItem.button?.effectiveAppearance ?? NSApp.effectiveAppearance
        let dark = isDark(appearance)
        barThemeDark = dark
        // 今日用量迷你双柱（数据源与周期分配图一致；周额度/每日 credits 任一缺失即隐藏）
        // 今日单柱：优先取周期分组内今天（actual/preset）；重置日上午（今天 = 重置日，
        // 不在分组 D1..D7 内）直读 series 当日值——新周期 14:20 才开始、此时值纯净，
        // 预设按当日权重，今日柱不因分组边界消失半天
        let cycleToday: (actual: Double, preset: Double)? = usage.week.flatMap { week in
            guard let budget = GLMCycleBudget.build(limit: week.limit, used: week.used,
                                                    reset: week.reset, now: Date(),
                                                    daily: usage.dailyCredits) else { return nil }
            if let day = budget.days.first(where: { Calendar.current.isDateInToday($0.date) }),
               let actual = day.actual {
                return (actual, day.preset)
            }
            guard let resetDate = week.reset, Calendar.current.isDateInToday(resetDate),
                  let actual = usage.dailyCredits?[GLMCycleBudget.seriesKey(for: resetDate)] else { return nil }
            return (actual, week.limit * GLMCycleBudget.dayWeight(resetDate))
        }
        let todayBar = cycleToday.flatMap { StackImage.TodayBar(actual: $0.actual, preset: $0.preset) }
        // toolTip 显示最后成功时间而非渲染时间：断网时能直接看出数据有多旧
        var toolTip = "GLM 余额 · 5H最后成功 \(Fmt.lastOK(fiveHourLastOK))"
            + " · 7D最后成功 \(Fmt.lastOK(weekLastOK))"
            + " · 今日Token最后成功 \(Fmt.lastOK(tokensTodayLastOK))"
            + " · 7天Token最后成功 \(Fmt.lastOK(tokens7dLastOK))"
            + " · 30天Token最后成功 \(Fmt.lastOK(tokens30dLastOK))"
            + " · MCP最后成功 \(Fmt.lastOK(toolsLastOK))"
        if let today = cycleToday {
            statusItem.button?.toolTip = (statusItem.button?.toolTip ?? "")
                + " · 今日 \(Fmt.credits(today.actual)) / 预设 \(Fmt.credits(today.preset)) credits"
        }
        if UpdateProgressController.shared.isActive {
            toolTip += " · \(UpdateProgressController.shared.statusLine)"
        }
        let renderKey = BarRenderKey(line1: line1, line2: line2, dark: dark, toolTip: toolTip, todayBar: todayBar)
        if force || statusItem.button?.image == nil || renderKey != lastBarRenderKey {
            statusItem.button?.image = StackImage.make(line1: line1, line2: line2, todayBar: todayBar)
            statusItem.button?.title = ""
            statusItem.button?.toolTip = toolTip
            lastBarRenderKey = renderKey
        }
        writeStatus(line1: (marks1.isEmpty ? "" : marks1.joined() + " ") + "\(line1.label) \(line1.value)",
                    line2: (marks2.isEmpty ? "" : marks2.joined() + " ") + "\(line2.label) \(line2.value)",
                    peakLine: peak.line)
    }

    // status.json 写盘（2026-11-21 加固）：主线程只构造不可变快照提交；原子写、内容去重与
    // ≥60s 心跳、写盘合并都由 GLMStatusWriter 在专用串行队列完成，不再占用主线程。
    // 旧 1s 限频由写盘器去重取代（时间戳字段剔除出比对 payload，更新下载高频 renderBar 不再触发写盘）。
    private lazy var statusWriter: GLMStatusWriter = {
        // 预览/GUI 回归进程与自检同款隔离：不写真实自诊断文件（临时目录，系统自动回收）
        GLMStatusWriter(directory: preview ? NSTemporaryDirectory() + "GlmUsage-preview-status" : Self.supportDir)
    }()

    // 自诊断：把渲染内容经 GLMStatusWriter 写到本地，便于排查
    private func writeStatus(line1: String, line2: String, peakLine: String) {
        let now = Date()
        // 重置卡/套餐自诊断（只含到期时间与名称，不含任何密钥）
        var cardsStatus: [String] = []
        if let c = usage.resetCards {
            cardsStatus += GLMFreshness.availableCards(c.fiveHour ?? [], now: Date())
                .map { "5h:" + Fmt.fullTime.string(from: $0) }
            cardsStatus += GLMFreshness.availableCards(c.week ?? [], now: Date())
                .map { "week:" + Fmt.fullTime.string(from: $0) }
        }
        let lastSuccess: [String: String] = [
            "fiveHour": fiveHourLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "week": weekLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "tokensToday": tokensTodayLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "tokens7d": tokens7dLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "tokens30d": tokens30dLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "tools30d": toolsLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "fiveHourCards": fiveHourCardsLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "weekCards": weekCardsLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "subscription": subscriptionLastOK.map { Fmt.iso8601.string(from: $0) } ?? ""
        ]
        let stale: [String: Bool] = [
            "fiveHour": fiveHourStale, "week": weekStale,
            "tokensToday": tokensTodayStale, "tokens7d": tokens7dStale,
            "tokens30d": tokens30dStale, "tools30d": toolsStale,
            "fiveHourCards": fiveHourCardsStale, "weekCards": weekCardsStale,
            "subscription": subscriptionStale
        ]
        let errors: [String: String] = [
            "fiveHour": usage.fiveHourError ?? "", "week": usage.weekError ?? "",
            "tokensToday": usage.tokensTodayError ?? "", "tokens7d": usage.tokens7dError ?? "",
            "tokens30d": usage.tokens30dError ?? "", "tools30d": usage.toolsError ?? "",
            "fiveHourCards": usage.fiveHourCardsError ?? "", "weekCards": usage.weekCardsError ?? "",
            "subscription": usage.subscriptionError ?? ""
        ]
        let info: [String: Any] = [
            "line1": line1,
            "line2": line2,
            "peak": peakLine,
            "updatedAt": Fmt.iso8601.string(from: now),
            "lastAttemptAt": Fmt.iso8601.string(from: lastAttemptAt),
            "version": BuildInfo.version,
            "updateAvailable": UpdateChecker.shared.available,
            "lastSuccess": lastSuccess,
            "stale": stale,
            "errors": errors,
            "warnings": ["fiveHour": usage.fiveHourWarning ?? "", "week": usage.weekWarning ?? ""],
            "fiveHourRemaining": usage.fiveHour?.usedRemainingRatio ?? -1,
            "weekRemaining": usage.week?.usedRemainingRatio ?? -1,
            "dailyCreditsDays": usage.dailyCredits?.count ?? 0,
            "dailyCreditsLastOK": cycleCreditsLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "dailyCreditsError": usage.dailyCreditsError ?? "",
            "level": usage.level ?? "",
            "quotaError": usage.quotaError ?? "",
            "tokensError": usage.tokensError ?? "",
            "resetCards": cardsStatus,
            "pendingResets": pendingResetKeys.keys.sorted(),
            "subscription": usage.subscription?.name ?? "",
            "subscriptionExpire": usage.subscription?.expireDate.map { Fmt.iso8601.string(from: $0) } ?? ""
        ]
        statusWriter.submit(GLMStatusWriter.Snapshot(payload: info))
    }

    // 下拉面板
    // 历史上此处还构造过一个 NSMenu（menu delegate 从未接线、从未展示，文案需人肉与面板同步）；
    // 2026-11-08 review 确认死代码后整段切除。面板打开时的刷新与更新检查在 togglePanel 内完成。

    /// 面板显示状态的统一判定：Popover 弹出中，或 preview 预览窗口模式（无 Popover，常显）。
    private var panelDisplayed: Bool { popover.isShown || (preview && !previewPopover) }

    /// 面板树内容快照：收敛 buildPanel 实际读取的全部输入（字段口径见 GLMPanelSnapshot 头注）。
    /// 只在主线程调用；原始 Date 一律转分钟粒度展示文案，连续比例量化，保证快照相等 ⇔ 渲染相等。
    private func currentPanelSnapshot() -> GLMPanelSnapshot {
        let now = Date()
        let recovery = GLMConnectionRecovery.action(quotaError: usage.quotaError, resetError: usage.resetCardsError)
        let needsPlanConnection = GLMConnectionRecovery.action(quotaError: usage.quotaError, resetError: nil) != .none
        let resetLoginUnsupported = usage.resetCardsError == CredStore.newCredentialMessage
        var s = GLMPanelSnapshot()
        // 结构层
        s.layout = panelLayout
        s.showingCardSettings = showingCardSettings
        s.updateProgressActive = UpdateProgressController.shared.isActive
        s.updateConfirmation = updateConfirmation.map { .init(tag: $0.tag, notes: $0.notes) }
        s.updateButtonVisible = (UpdateChecker.shared.available && !preview)
            || (preview && CommandLine.arguments.contains("--preview-update-notes"))
        s.recoveryAction = recovery
        s.structure = .init(tokenExpanded: tokenExpanded, modelExpandedWindows: expandedModelWindows,
                            mcpExpanded: mcpExpanded, dailyExpanded: dailyExpanded, cycleExpanded: cycleExpanded,
                            historyExpanded: historyExpanded,
                            speedExpanded: speedExpanded, cacheExpanded: cacheExpanded,
                            speedPeriod: speedStatsPeriod, cachePeriod: cacheStatsPeriod)
        // 头部 / 底部
        s.planTier = GLMPlanTier.resolve(subscription: usage.subscription,
            subscriptionFresh: !subscriptionStale && subscriptionLastOK != nil
                && (usage.subscription?.expireDate.map { $0 > now } ?? true),
            level: usage.level,
            levelFresh: !isStale(planLevelLastOK, hasData: usage.level != nil, after: quotaStaleAfter) && planLevelLastOK != nil)
        s.planPillTooltip = usage.subscription?.name ?? s.planTier.title
        s.accountEmail = usage.accountEmail
        s.lastAttemptText = Fmt.time(lastAttemptAt)
        s.updateMessage = updateMessage
        // 主额度（7 天窗口）成功时间：GLMFreshness 失败时保留旧值，绝不把时间跳到失败时刻；
        // 失败信号（含「最后成功」原文 tooltip）复用 quota.week.errorLine
        s.quotaLastOKText = Fmt.time(weekLastOK)
        s.refreshInFlight = manualRefreshInFlight
        // 额度卡
        func quotaWindow(_ entry: LimitEntry?, _ error: String?, _ warning: String?, _ last: Date?, _ stale: Bool) -> GLMPanelSnapshot.QuotaCard.Window {
            let ratio = entry?.usedRemainingRatio
            var window = GLMPanelSnapshot.QuotaCard.Window()
            window.percentText = Fmt.pct(ratio)
            window.bandPercent = ratio.map { GLMPanelSnapshot.quantizedRatio($0).band } ?? -1
            window.barFill = ratio.map { GLMPanelSnapshot.quantizedRatio($0).fill }
            window.resetText = entry?.reset.map { Fmt.weekDayTime($0) } ?? "时间未知"
            if let e = entry { window.remainingLine = "剩余 \(Fmt.credits(e.remaining)) / \(Fmt.credits(e.limit)) credits" }
            if needsPlanConnection && error == usage.quotaError {
                if let last { window.lastOKLine = "上次更新 \(Fmt.lastOK(last))" }
            } else if let e = error {
                window.errorLine = "刷新失败：\(e) · 最后成功 \(Fmt.lastOK(last))"
            }
            window.warningLine = warning.map { "部分数据异常：\($0)" }
            if error == nil && stale { window.staleLine = "数据已过期 · 最后成功 \(Fmt.lastOK(last))" }
            return window
        }
        s.quota.fiveHour = quotaWindow(usage.fiveHour, usage.fiveHourError, usage.fiveHourWarning, fiveHourLastOK, fiveHourStale)
        s.quota.week = quotaWindow(usage.week, usage.weekError, usage.weekWarning, weekLastOK, weekStale)
        let subscriptionError = needsPlanConnection && usage.subscriptionError == usage.quotaError ? nil : usage.subscriptionError
        if let sub = usage.subscription {
            s.quota.subscriptionLine = "套餐到期：\(sub.expireDate.map { Fmt.fullTime.string(from: $0) } ?? "暂无数据")"
        }
        if let error = subscriptionError {
            s.quota.subscriptionErrorLine = "套餐刷新失败：\(error) · 最后成功 \(Fmt.lastOK(subscriptionLastOK))"
        } else if subscriptionStale {
            s.quota.subscriptionStaleLine = "套餐数据已过期 · 最后成功 \(Fmt.lastOK(subscriptionLastOK))"
        }
        // 峰谷卡（--preview-peak 强制按下个高峰时刻渲染，与 buildPanel 同源）
        let peakNow = CommandLine.arguments.contains("--preview-peak") ? Peak.nextPeakStart(now) : now
        let peakInfo = Peak.display(at: peakNow)
        s.peak = .init(isPeak: peakInfo.isPeak, badge: peakInfo.badge, discount: peakInfo.discount,
                       nextLabel: peakInfo.nextLabel, nextTime: peakInfo.nextTime)
        // 重置卡卡
        s.resetCards.loginUnsupported = resetLoginUnsupported
        s.resetCards.useButtonEnabled = !resetUseInFlight
        if !resetLoginUnsupported {
            if let count = usage.resetCards?.availableCount(now: now), count > 0 { s.resetCards.countText = "×\(count)" }
            if let c = usage.resetCards {
                for (name, dates) in [("5 小时卡", c.fiveHour), ("周卡", c.week)] {
                    if let dates = dates {
                        let available = GLMFreshness.availableCards(dates, now: now)
                        if available.isEmpty { s.resetCards.rows.append(.init(name: name, detail: "暂无可用", warning: false)) }
                        for d in available {
                            s.resetCards.rows.append(.init(name: name, detail: "\(Fmt.expires(d)) 过期",
                                                           warning: d.timeIntervalSinceNow <= 72 * 3600))
                        }
                    }
                }
            } else {
                s.resetCards.emptyText = "暂无数据"
            }
            for (name, error, stale, last) in [("5 小时卡", usage.fiveHourCardsError, fiveHourCardsStale, fiveHourCardsLastOK),
                                               ("周卡", usage.weekCardsError, weekCardsStale, weekCardsLastOK)] {
                let message = error.map {
                    "\(name)获取失败：\($0)（ZCode 登录态可能过期，打开 ZCode 后重试） · 最后成功 \(Fmt.lastOK(last))"
                } ?? (stale ? "\(name)数据已过期 · 最后成功 \(Fmt.lastOK(last))" : nil)
                if let message { s.resetCards.errorLines.append(message) }
            }
        } else {
            s.resetCards.emptyText = "请在 ZCode 的「使用统计 → 编程套餐」查看和使用"
        }
        // 用量情况卡（三窗数值 + 明细 + 异常/过期行）
        func usageWindow(_ name: String, _ stats: ModelUsage?, _ last: Date?, _ stale: Bool, _ error: String?) -> GLMPanelSnapshot.UsageCard.Window {
            var window = GLMPanelSnapshot.UsageCard.Window()
            window.totalTokensText = stats.map { Fmt.tokens($0.totalTokens) } ?? "--"
            window.totalCallsText = stats.map { Fmt.count($0.totalCalls) } ?? "--"
            window.models = (stats.map { TokenModelList.visible($0.byModel) } ?? [])
                .map { .init(name: $0.name, tokensText: Fmt.tokens($0.tokens)) }
            if needsPlanConnection && error == usage.quotaError {
                if let last { window.lastOKLine = "\(name)上次更新 \(Fmt.lastOK(last))" }
            } else if let e = error {
                window.errorLine = "\(name)刷新失败：\(e) · 最后成功 \(Fmt.lastOK(last))"
            } else if stale {
                window.staleLine = "\(name)数据已过期 · 最后成功 \(Fmt.lastOK(last))"
            }
            return window
        }
        s.usage.today = usageWindow("今日", usage.tokensToday, tokensTodayLastOK, tokensTodayStale, usage.tokensTodayError)
        s.usage.sevenDays = usageWindow("近 7 天", usage.tokens7d, tokens7dLastOK, tokens7dStale, usage.tokens7dError)
        s.usage.thirtyDays = usageWindow("近 30 天", usage.tokens30d, tokens30dLastOK, tokens30dStale, usage.tokens30dError)
        // 每日用量卡
        s.daily.buckets = usage.dailyTokens
        s.daily.selectedIndex = dailySelectedIndex
        s.daily.pendingNote = usage.dailyTokens != nil && (usage.dailyTokensError != nil || dailyStale)
        // 本周期额度分配卡：预算整值入快照（重算确定性，同一天+同一份数据 ⇒ 相等）
        s.cycle.budget = usage.week.flatMap { week in
            GLMCycleBudget.build(limit: week.limit, used: week.used, reset: week.reset,
                                 now: now, daily: usage.dailyCredits)
        }
        s.cycle.hasData = usage.dailyCredits != nil
        s.cycle.pendingNote = usage.dailyCredits != nil && (usage.dailyCreditsError != nil || cycleCreditsStale)
        s.cycle.selectedIndex = cycleSelectedIndex
        // 额度周期回顾卡（备注口径与 buildPanel 逐字一致）
        let historyState = historySnapshot?.state ?? GLMQuotaCycleState()
        s.history.records = historyState.closed + (historyState.current.map { [$0] } ?? [])
        s.history.browser = historyBrowser
        s.history.pending = historyState.pending != nil
        var historyNotes: [String] = []
        if historySnapshot?.isLoading == true { historyNotes.append("加载历史中") }
        if historySnapshot?.isProtected == true { historyNotes.append("历史文件受保护") }
        else if historySnapshot?.isUnsaved == true { historyNotes.append("历史未保存") }
        if historySnapshot?.isVolatile == true { historyNotes.append("仅保留本次运行") }
        if !preview && historyState.current != nil && weekStale { historyNotes.append("额度待更新，余额为最后观测") }
        if historyState.operations.values.contains(where: { $0.isWeek && $0.result == .confirmedUsed && !$0.attributionProven }) {
            historyNotes.append("本机用卡归属未确认")
        }
        if historyState.current.map({ $0.expectedResetAt < now && historyState.pending == nil }) == true {
            historyNotes.append("等待窗口更新")
        }
        s.history.status = historyNotes.isEmpty ? nil : historyNotes.joined(separator: " · ")
        // MCP 工具卡
        if mcpExpanded {
            s.mcp.contentLine = usage.tools30d.map {
                "网络搜索 \(Fmt.count($0.networkSearch)) 次 · 网页读取 \(Fmt.count($0.webRead)) 次"
            } ?? "暂无数据"
        }
        if needsPlanConnection && usage.toolsError == usage.quotaError {
            if toolsLastOK != nil { s.mcp.lastOKLine = "上次更新 \(Fmt.lastOK(toolsLastOK))" }
        } else if let e = usage.toolsError {
            s.mcp.errorLine = "MCP 刷新失败：\(e) · 最后成功 \(Fmt.lastOK(toolsLastOK))"
        } else if toolsStale {
            s.mcp.staleLine = "MCP 数据已过期 · 最后成功 \(Fmt.lastOK(toolsLastOK))"
        }
        // 模型速度 / 缓存命中卡
        func statsCard(_ expanded: Bool, _ period: GLMLocalModelStats.Period) -> GLMPanelSnapshot.StatsCard {
            var card = GLMPanelSnapshot.StatsCard()
            card.period = period
            if let error = localModelStatsError {
                card.errorLine = error
                return card
            }
            guard expanded else { return card }
            guard let snapshot = localStats(for: period) else {
                card.contentLine = "暂无数据"   // 尚无本机快照（与 buildPanel 原 else 分支文案一致）
                return card
            }
            let speedRows = snapshot.speedRows()
            if speedRows.isEmpty {
                card.contentLine = period.emptySpeedText
                return card
            }
            card.rows = speedRows.map {
                let stat = GLMLocalModelStats.speedStat($0)
                return .init(name: $0.name, statA: stat.speed, statB: stat.ttft)
            }
            return card
        }
        func cacheCard(_ expanded: Bool, _ period: GLMLocalModelStats.Period) -> GLMPanelSnapshot.StatsCard {
            var card = GLMPanelSnapshot.StatsCard()
            card.period = period
            if let error = localModelStatsError {
                card.errorLine = error
                return card
            }
            guard expanded else { return card }
            guard let snapshot = localStats(for: period) else {
                card.contentLine = "暂无数据"
                return card
            }
            let cacheRows = snapshot.cacheRows()
            if cacheRows.isEmpty {
                card.contentLine = period.emptyCacheText
                return card
            }
            if let overall = snapshot.overall {
                let stat = GLMLocalModelStats.cacheStat(overall)
                card.rows.append(.init(name: "整体", statA: stat.hit, statB: stat.input))
            }
            card.rows += cacheRows.map {
                let stat = GLMLocalModelStats.cacheStat($0)
                return .init(name: $0.name, statA: stat.hit, statB: stat.input)
            }
            return card
        }
        s.speed = statsCard(speedExpanded, speedStatsPeriod)
        s.cache = cacheCard(cacheExpanded, cacheStatsPeriod)
        return s
    }

    /// 数据合并后的统一重建入口。
    /// force=true：结构性变化（显隐/排序/恢复默认/展开收起/设置页进出/确认横幅/进度行/用卡在途），
    /// 无条件整棵重建，不走快照短路。
    /// force=false（数据路径）：
    /// - 面板未显示 → 只标脏，不拆建（打开路径 togglePanel 保证打开即最新）；
    /// - 确认横幅展示中 → 保持视图稳定（现状语义：数据刷新不打断横幅阅读）；
    /// - 面板显示中 → 快照与上次相同则跳过；不同则整棵重建（Stage 1 语义，Stage 2 改逐卡）。
    private func rebuildPanel(force: Bool = false) {
        if force { buildPanel(); return }
        if panelConfigured, updateConfirmation != nil { return }
        if !panelConfigured { buildPanel(); return }
        guard panelDisplayed else {
            panelDirty = true
            return
        }
        let snapshot = currentPanelSnapshot()
        guard snapshot != lastPanelSnapshot else {
            panelDirty = false
            return
        }
        applyPanelSnapshot(snapshot)
    }

    @objc private func restoreDefaultPanelLayout() {
        panelLayout = .default
        persistPanelLayout()
        showingCardSettings = false
        rebuildPanel(force: true)
    }

    @objc private func togglePanel() {
        if popover.isShown {
            // hover 打开且未固定：首次点击转常开（pin，Status Trio 语义，防误关），不关闭
            if panelPresentedByHover {
                panelPresentedByHover = false
                panelHoverController?.cancelPending()
                return
            }
            popover.performClose(nil)
            return
        }
        openPanel(byHover: false)
    }

    /// 打开面板。hover 打开与点击打开共用全路径（打开即最新、门控去重的刷新与更新检查），
    /// 仅来源标记与 panelPresentedByHover 语义不同；`refreshData=false` 用于模态弹窗返回后
    /// 原位恢复面板展示反馈，避免触发额外网络刷新。
    private func openPanel(byHover: Bool, refreshData: Bool = true) {
        panelPresentedByHover = byHover
        dailySelectedIndex = nil
        cycleSelectedIndex = nil
        if !preview && refreshData { refresh(tokens: false); checkForUpdate() }
        // 打开即最新：dailySelectedIndex 重置与关闭期间的数据变化都在此刻落树。
        // 快照一致（含未选中日的干净状态）时沿用现树，秒开；脏（关闭期有变化）则先重建再显示。
        // 横幅语义与首次配置仍走 rebuildPanel 的既有守卫。
        if panelConfigured && updateConfirmation == nil {
            let snapshot = currentPanelSnapshot()
            if snapshot != lastPanelSnapshot { buildPanel(with: snapshot) }
            panelDirty = false
        } else {
            rebuildPanel()
        }
        if let button = statusItem.button {
            applyBackgroundStyle()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if popover.isShown {
                installClickMonitors()
                panelHoverController?.installPanelTrackingIfNeeded()
            }
        }
        tracePopover(byHover ? "hover-open" : "open")
    }

    /// 模态连接设置 / 钥匙串授权弹窗会因 transient behavior 自动收起 popover；
    /// 展示反馈提示后按触发上下文决定恢复策略：
    /// - 同步模态返回（`.modalReturn`）：下一主队列 tick 激活应用并重展为常开面板，避免与
    ///   `NSAlert` / `SecurityAgent` 退场竞争焦点导致 `.transient` popover 闪关或无法 Esc 关闭；
    /// - 异步网络回调（`.asyncCallback`）：仅在应用仍活跃或面板已打开时展示/转常开，用户切走时不抢焦点打断。
    private func presentPanelForFeedback(trigger: PanelFeedbackTrigger) {
        switch panelFeedbackPresentationAction(
            isPreview: preview,
            isShown: popover.isShown,
            presentedByHover: panelPresentedByHover,
            trigger: trigger,
            appIsActive: NSApp.isActive
        ) {
        case .none:
            break
        case .pin:
            panelPresentedByHover = false
            panelHoverController?.cancelPending()
        case .reopen:
            panelHoverController?.cancelPending()
            if trigger == .modalReturn {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, !self.preview, !self.popover.isShown else { return }
                    self.panelHoverController?.cancelPending()
                    NSApp.activate(ignoringOtherApps: true)
                    self.openPanel(byHover: false, refreshData: false)
                }
            } else {
                openPanel(byHover: false, refreshData: false)
            }
        }
    }

    /// 状态栏图标的屏幕矩形（悬停几何与点击判定的共用基准）。
    private func statusItemButtonScreenFrame() -> NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        return frame.width > 0 && frame.height > 0 ? frame : nil
    }

    private func installClickMonitors() {
        removeClickMonitors()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let location = NSEvent.mouseLocation
            DispatchQueue.main.async {
                guard let self = self, self.popover.isShown else { return }
                if let button = self.statusItem.button, let window = button.window,
                   window.convertToScreen(button.convert(button.bounds, to: nil)).contains(location) { return }
                self.popover.performClose(nil)
            }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self = self, self.popover.isShown else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { self.popover.performClose(nil); return nil }
                return event
            }
            // 合成事件（离线回归）可能没有 event.window，按 windowNumber 解析；
            // 真实用户事件语义不变：点击面板/状态栏窗口内不关，窗外关闭
            let eventWindow = event.window ?? NSApp.window(withWindowNumber: event.windowNumber)
            if eventWindow === self.panelController.view.window || eventWindow === self.statusItem.button?.window {
                // 面板内点击即固定为常开（hover 呈现语义）；图标点击由 togglePanel 分派
                if eventWindow === self.panelController.view.window { self.panelPresentedByHover = false }
                return event
            }
            self.popover.performClose(nil)
            return event
        }
    }

    private func removeClickMonitors() {
        if let monitor = globalClickMonitor { NSEvent.removeMonitor(monitor); globalClickMonitor = nil }
        if let monitor = localClickMonitor { NSEvent.removeMonitor(monitor); localClickMonitor = nil }
    }

    func popoverDidClose(_ notification: Notification) {
        updateConfirmation = nil
        showingCardSettings = false
        panelPresentedByHover = false
        panelHoverController?.panelDidClose()
        removeClickMonitors()
        if previewPopover && CommandLine.arguments.contains("--preview-trace") {
            print("GLM_POPOVER_TRACE closed")
            fflush(stdout)
        }
    }

    @objc private func toggleToken() { tokenExpanded.toggle(); rebuildPanel(force: true) }

    // 面板标题行的小重置图标：一类卡可用直接确认；两类都有先选类型；无卡提示
    @objc private func onResetCardIcon(_ sender: NSButton) {
        guard !resetUseInFlight else { return }
        let f5 = GLMFreshness.availableCards(usage.resetCards?.fiveHour ?? [], now: Date())
        let wk = GLMFreshness.availableCards(usage.resetCards?.week ?? [], now: Date())
        switch (f5.isEmpty, wk.isEmpty) {
        case (true, true):
            setUpdateMessage("重置卡：暂无可用", dismissAfter: 4)
        case (false, true):
            beginUseReset(.fiveHour)
        case (true, false):
            beginUseReset(.week)
        case (false, false):
            let picker = NSMenu()
            let five = NSMenuItem(title: "使用 5 小时重置卡（剩 \(f5.count) 张）",
                                  action: #selector(onUseReset(_:)), keyEquivalent: "")
            five.target = self; five.representedObject = ResetCardType.fiveHour.rawValue
            let week = NSMenuItem(title: "使用周重置卡（剩 \(wk.count) 张）",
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
        let credential = CredStore.loadResetCredential()
        guard let (jwt, maas) = credential.tokens else {
            setUpdateMessage("使用\(type.displayName)失败：\(credential.error)", dismissAfter: 5); return
        }
        let available = GLMFreshness.availableCards(
            type == .fiveHour ? (usage.resetCards?.fiveHour ?? []) : (usage.resetCards?.week ?? []),
            now: Date())
        guard let nearest = available.min() else {
            setUpdateMessage("\(type.displayName)：暂无可用", dismissAfter: 4); return
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "使用一张\(type.displayName)？"
        alert.informativeText = "剩余 \(available.count) 张，最近一张 \(Fmt.expires(nearest)) 到期。\n使用后立即重置对应额度窗口，操作不可撤销。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "使用")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        resetUseInFlight = true
        // 上次结果未知则复用同一幂等 key（服务器按 key 幂等，重试不会重复扣卡）
        let key: String
        let isNew: Bool
        if let existing = pendingResetKeys[type.rawValue] {
            key = existing.key; isNew = false
        } else {
            let fresh = UUID().uuidString
            pendingResetKeys[type.rawValue] = .init(key: fresh, createdAt: Date())
            persistPendingResetKeys()
            key = fresh; isNew = true
        }
        let livePlan = CredStore.loadPlanCredentialTyped()
        bindPlanCredential(livePlan.key)
        bindHistoryContext(livePlan.context)
        let operationHash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let createdAt = pendingResetKeys[type.rawValue]!.createdAt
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
        rebuildPanel(force: true)   // 用卡在途：按钮禁用态翻转，结构变化不走快照短路
        Fetcher.useResetCard(jwt: jwt, maas: maas, resetType: type, idempotencyKey: key) { [weak self] outcome in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.resetUseInFlight = false
                if let attempt {
                    let current = CredStore.loadPlanCredentialTyped()
                    self.bindPlanCredential(current.key)
                    self.bindHistoryContext(current.context)
                    let stillAttributable = current.key.map { attempt.token.context.mayAttributeReset(planCredential: $0, resetCredential: maas) } ?? false
                    if outcome.used && type == .week { self.historyCoordinator?.advanceEpoch(ifCurrent: attempt.token) }
                    self.historyCoordinator?.record(.init(operationHash: operationHash, originalRequestedAt: createdAt,
                        responseAt: Date(), isWeek: type == .week, result: GLMHistoryAdapter.operationResult(outcome),
                        baselineCycleID: attempt.baseline, attributionProven: attempt.attributable && stillAttributable), token: attempt.token)
                    if outcome.used || !outcome.retryable { self.historyResetAttempts.removeValue(forKey: operationHash) }
                }
                if outcome.used {
                    self.pendingResetKeys.removeValue(forKey: type.rawValue)
                    self.persistPendingResetKeys()
                    self.setUpdateMessage("已使用\(type.displayName) ✓", dismissAfter: 3)
                } else {
                    if !outcome.retryable {
                        self.pendingResetKeys.removeValue(forKey: type.rawValue)
                        self.persistPendingResetKeys()
                    }
                    let suffix = outcome.retryable ? "（结果未知，已保留防重扣凭证，可安全重试）" : ""
                    self.setUpdateMessage("使用\(type.displayName)失败：\(outcome.error ?? "未知错误")\(suffix)", dismissAfter: 6)
                }
                // 成功/失败都刷新额度与卡数：成功立刻反映新窗口，结果未知用于对账
                self.refresh(tokens: false, manual: true)
                // 服务端从确认用卡到额度接口反映新窗口可能有秒级延迟：成功后 3 秒补刷一次，避免用量条短暂停在旧值
                if outcome.used {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        self?.refresh(tokens: false)
                    }
                }
            }
        }
    }
    @objc private func toggleModels(_ sender: NSButton) {
        let index = sender.tag
        guard (0..<3).contains(index) else { return }
        if expandedModelWindows.contains(index) { expandedModelWindows.remove(index) }
        else { expandedModelWindows.insert(index) }
        rebuildPanel(force: true)
    }
    @objc private func toggleMCP() { mcpExpanded.toggle(); rebuildPanel(force: true) }
    @objc private func toggleDaily() { dailyExpanded.toggle(); rebuildPanel(force: true) }
    @objc private func toggleCycle() { cycleExpanded.toggle(); rebuildPanel(force: true) }
    @objc private func toggleHistory() { historyExpanded.toggle(); rebuildPanel(force: true) }
    // 版本点击等临时状态行；dismissAfter 到点后自动清除（与 CodexUsage 一致）
    private func setUpdateMessage(_ message: String?, dismissAfter: TimeInterval? = nil) {
        updateMessageDismissal?.cancel()
        updateMessageDismissal = nil
        updateMessage = message
        rebuildPanel()
        if message != nil, let delay = dismissAfter {
            let dismissal = DispatchWorkItem { [weak self] in self?.setUpdateMessage(nil) }
            updateMessageDismissal = dismissal
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: dismissal)
        }
    }

    @objc private func manualUpdate() {
        if preview { setUpdateMessage("预览：当前已是最新版本", dismissAfter: 3); return }
        setUpdateMessage("正在检查更新…")
        UpdateChecker.shared.check(force: true) { [weak self] in
            guard let self = self else { return }
            let message = UpdateChecker.shared.lastError ?? (UpdateChecker.shared.available ? "发现新版本" : "当前已是最新版本")
            self.setUpdateMessage(message, dismissAfter: 3)
        }
    }

    private func installPreviewData() {
        if CommandLine.arguments.contains("--preview-quota-history") {
            let stateName = CommandLine.arguments.first(where: { $0.hasPrefix("--preview-quota-history-state=") }).map { String($0.dropFirst("--preview-quota-history-state=".count)) } ?? "long"
            var history = GLMQuotaCycleState()
            let count = stateName == "empty" ? 0 : stateName == "short" ? 1 : 13
            let base = Date(timeIntervalSince1970: 1_799_000_000)
            for i in 0..<count {
                let at = base.addingTimeInterval(Double(i) * 604800)
                let remaining = i == 0 ? 0.0 : i == 5 ? 1900.0 : Double(10000 - ((i * 733) % 10000))
                let observation = GLMQuotaObservation(requestStartedAt: at, observedAt: at.addingTimeInterval(1),
                    limitCredits: 10000, reportedUsedCredits: 10000 - remaining,
                    remainingCredits: remaining, resetAt: at.addingTimeInterval(604800), planLevel: "PRO")
                var record = GLMQuotaCycleRecord(observation, startKind: i == 0 ? .firstObserved : .observedTransition)
                if i == count - 1 { history.current = record }
                else {
                    record.end = [.natural, .redeemed, .unknownChange, .gap, .specificationChanged][i % 5]
                    history.closed.append(record)
                }
            }
            if stateName == "long", let current = history.current {
                let last = current.lastObservation
                let candidate = GLMQuotaObservation(requestStartedAt: last.observedAt.addingTimeInterval(10), observedAt: last.observedAt.addingTimeInterval(11), limitCredits: last.limitCredits, reportedUsedCredits: 1000, remainingCredits: 9000, resetAt: last.resetAt.addingTimeInterval(1000), planLevel: last.planLevel)
                history.pending = GLMQuotaCycleCandidate(baselineID: current.id, first: candidate, reason: .unknownChange)
            }
            historySnapshot = GLMQuotaCycleSnapshot(state: history, isVolatile: stateName == "volatile", isProtected: stateName == "protected", isUnsaved: stateName == "unsaved")
        }
        let now = Date()
        let newZCode = CommandLine.arguments.contains("--preview-new-zcode")
        let empty = CommandLine.arguments.contains("--preview-empty")
        usage.level = "Pro"
        usage.subscription = SubscriptionInfo(name: "GLM Coding Pro", expireDate: now.addingTimeInterval(31_536_000))
        usage.fiveHour = LimitEntry(label: "5 小时窗口", isFiveHour: true, limit: 2000, used: 640, remaining: 1360, usedRatio: 0.32, reset: now.addingTimeInterval(7200))
        usage.week = LimitEntry(label: "7 天额度", isFiveHour: false, limit: 10000, used: 2700, remaining: 7300, usedRatio: 0.27, reset: now.addingTimeInterval(259200))
        let stats = ModelUsage(totalTokens: 1840000, totalCalls: 142, byModel: [("glm-4.7", 1200000), ("glm-4.5-air", 640000)])
        usage.tokensToday = stats; usage.tokens7d = stats; usage.tokens30d = stats
        usage.tools30d = ToolUsage(networkSearch: 36, webRead: 18)
        usage.resetCards = ResetCards(fiveHour: [now.addingTimeInterval(864000)], week: [now.addingTimeInterval(1728000)])
        fiveHourLastOK = now; weekLastOK = now; tokensTodayLastOK = now; tokens7dLastOK = now; tokens30dLastOK = now; toolsLastOK = now; fiveHourCardsLastOK = now; weekCardsLastOK = now
        dailyLastOK = now   // 预览每日桶视为新鲜，避免误显「待更新」
        cycleCreditsLastOK = now   // 预览每日 credits 同上
        subscriptionLastOK = now
        if CommandLine.arguments.contains("--preview-quota-alignment") {
            // usedRatio 0 → 剩余 100% + 时间未知，即百分比列最宽展示值（曾因列宽 40pt 把 "100%" 折成两行）
            usage.fiveHour = LimitEntry(label: "5 小时窗口", isFiveHour: true, limit: 2000, used: 0, remaining: 2000, usedRatio: 0, reset: nil)
            usage.subscription = SubscriptionInfo(name: "GLM Coding Pro", expireDate: Date(timeIntervalSince1970: 1_820_000_000))
            subscriptionLastOK = now
        }
        if empty {
            usage.tokensToday = nil
            usage.tokens7d = ModelUsage(totalTokens: 0, totalCalls: 0, byModel: [])
        }
        if newZCode {
            usage.subscription = nil; usage.level = nil; subscriptionLastOK = nil
            if empty {
                usage = UsageData()
                fiveHourLastOK = nil; weekLastOK = nil; fiveHourCardsLastOK = nil; weekCardsLastOK = nil
                tokensTodayLastOK = nil; tokens7dLastOK = nil; tokens30dLastOK = nil; toolsLastOK = nil
            }
            let error = CredStore.newCredentialMessage
            usage.quotaError = error; usage.fiveHourError = error; usage.weekError = error
            usage.fiveHourCardsError = error; usage.weekCardsError = error; usage.resetCardsError = error
            usage.tokensTodayError = error; usage.tokens7dError = error; usage.tokens30dError = error
            usage.dailyTokensError = error; usage.toolsError = error; usage.subscriptionError = error
        }
        if CommandLine.arguments.contains("--preview-errors") {
            usage.week = nil; usage.weekError = "模拟网络错误：无法获取额度"
            usage.tokensTodayError = "模拟服务端错误，保留上次结果"
            usage.toolsError = "模拟 MCP 认证失败"
            usage.fiveHourCardsError = "模拟登录过期"
        }
        if CommandLine.arguments.contains("--preview-long") {
            expandedModelWindows.insert(0)
            usage.tokensToday = ModelUsage(totalTokens: 9000000, totalCalls: 500, byModel: (1...30).map { ("glm-very-long-model-name-\($0)", Double($0 * 10000)) })
            // 头部长套餐名：验证 badge 截断不挤压标题（280/336 截图矩阵用）
            usage.subscription = SubscriptionInfo(
                name: "GLM Coding Plan Max 年度订阅超长套餐名称示例用于截断验证",
                expireDate: now.addingTimeInterval(31_536_000))
            subscriptionLastOK = now
        }
        // 更新进度行预览：updating 为下载中 62%；updating-install 为安装重启阶段（含重启预告）
        if CommandLine.arguments.contains("--preview-updating-install") {
            UpdateProgressController.shared.simulateForPreview(phase: .installing, fraction: 100)
        } else if CommandLine.arguments.contains("--preview-updating") {
            UpdateProgressController.shared.simulateForPreview(phase: .downloading, fraction: 62)
        }
        // 每日用量预览：合成 30 个自然日桶（今日部分累计进图，与生产 frame 规则一致）。
        // 预览仅展示目标体验；生产数据来自真实接口（Gate 已于 2026-11-06 验收）。
        usage.dailyTokens = (newZCode && empty) || CommandLine.arguments.contains("--preview-daily-unavailable")
            ? nil : previewDailyBuckets()
        // 本周期额度分配预览：与预览周窗口（limit 10000 / used 2700 / 3 天后重置）对齐的
        // 每日 credits；已过日（idx1..3）合计 2200 → 首日由减法推导出 500，总量严格配平
        usage.dailyCredits = empty ? nil : previewDailyCredits()
        // 头部邮箱预览（假数据；生产邮箱只来自现有凭据库且不可得即隐藏）
        if CommandLine.arguments.contains("--preview-email") {
            usage.accountEmailIsZCode = CommandLine.arguments.contains("--preview-email-zcode")
            usage.accountEmail = CommandLine.arguments.contains("--preview-email-long")
                ? "long-username.glm.account@example-mail.cn" : "preview@example.com"
        }
        // 模型速度/缓存命中预览：直接构造快照（绝不读真实库）；数值对齐计划文档 2026-11-15 实测基线，
        // 行文案由生产 speedStat/cacheStat 生成，供 GUI 回归断言精确匹配。
        func statsOverall(_ rows: [GLMLocalModelStats.ModelRow]) -> GLMLocalModelStats.ModelRow {
            let input = rows.reduce(0.0) { $0 + $1.inputTokens }
            let cacheRead = rows.reduce(0.0) { $0 + $1.cacheReadTokens }
            let hasActivity = rows.contains { $0.cacheHitRate != nil }
            return GLMLocalModelStats.ModelRow(name: "整体", requests: rows.reduce(0) { $0 + $1.requests },
                decodeSamples: 0, decodeTps: nil, avgTtftMs: nil, outputTokens: 0,
                inputTokens: input, cacheReadTokens: cacheRead,
                cacheHitRate: hasActivity && input > 0 ? cacheRead / input : nil)
        }
        let stats7dRows: [GLMLocalModelStats.ModelRow] = [
            .init(name: "glm-5.3-flashx", requests: 519, decodeSamples: 503, decodeTps: 153.2, avgTtftMs: 2300,
                  outputTokens: 9_000_000, inputTokens: 97_000_000, cacheReadTokens: 94_180_000,
                  cacheHitRate: 94_180_000.0 / 97_000_000.0),
            .init(name: "GLM-5.3-Flash", requests: 2354, decodeSamples: 1712, decodeTps: 58.1, avgTtftMs: 3900,
                  outputTokens: 8_000_000, inputTokens: 328_400_000, cacheReadTokens: 316_300_000,
                  cacheHitRate: 316_300_000.0 / 328_400_000.0),
            .init(name: "k3.1-pro", requests: 519, decodeSamples: 203, decodeTps: 39.7, avgTtftMs: 8700,
                  outputTokens: 4_000_000, inputTokens: 84_000_000, cacheReadTokens: 82_000_000,
                  cacheHitRate: 82_000_000.0 / 84_000_000.0),
            .init(name: "claude-sonnet-5-5", requests: 300, decodeSamples: 280, decodeTps: 130.6, avgTtftMs: 6400,
                  outputTokens: 3_000_000, inputTokens: 31_800_000, cacheReadTokens: 24_200_000,
                  cacheHitRate: 24_200_000.0 / 31_800_000.0),
            .init(name: "deepseek-flash", requests: 13, decodeSamples: 9, decodeTps: 45.0, avgTtftMs: 5200,
                  outputTokens: 300_000, inputTokens: 284_000, cacheReadTokens: 0, cacheHitRate: nil)
        ]
        let stats7d = GLMLocalModelStats.Snapshot(rows: stats7dRows, overall: statsOverall(stats7dRows))
        localModelStats7d = stats7d
        localModelStats30d = stats7d
        let statsTodayRows: [GLMLocalModelStats.ModelRow] = [
            .init(name: "GLM-5.3-Flash", requests: 40, decodeSamples: 31, decodeTps: 61.4, avgTtftMs: 3600,
                  outputTokens: 600_000, inputTokens: 5_200_000, cacheReadTokens: 5_000_000,
                  cacheHitRate: 5_000_000.0 / 5_200_000.0)
        ]
        localModelStatsToday = GLMLocalModelStats.Snapshot(rows: statsTodayRows, overall: statsOverall(statsTodayRows))
        if empty {
            localModelStatsToday = nil; localModelStats7d = nil; localModelStats30d = nil; localModelStatsError = nil
        }
        if CommandLine.arguments.contains("--preview-errors") {
            localModelStatsError = "模拟本机数据读取失败"
        }
    }

    /// 合成本周期每日 credits（仅预览）：与预览周窗口对齐（分组 D1 = 重置日−7 … D7 = 重置日−1）。
    /// 已过日 idx1..3 = 600/900/700（合计 2200），首日由 GLMCycleBudget 减法推导出
    /// 2700 − 2200 = 500；idx0 本身不入字典（生产口径同样由减法得出）
    private func previewDailyCredits() -> [String: Double] {
        let cal = Calendar.current
        let resetDay = cal.startOfDay(for: Date().addingTimeInterval(259_200))
        let first = cal.date(byAdding: .day, value: -7, to: resetDay) ?? resetDay
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        let byIndex: [Int: Double] = [1: 600, 2: 900, 3: 700]
        var result: [String: Double] = [:]
        for (k, value) in byIndex {
            if let day = cal.date(byAdding: .day, value: k, to: first) {
                result[fmt.string(from: day)] = value
            }
        }
        return result
    }

    /// 合成每日桶（仅预览/离线测试）：确定性伪随机高度 + 固定零日/缺日位点，
    /// 窗口与生产一致（今日-29 ... 今日，含今日部分累计），
    /// 交互测试依赖位点稳定，改位点必须同步 --preview-daily-test 的断言
    private func previewDailyBuckets() -> [GLMDayBucket] {
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        var buckets: [GLMDayBucket] = []
        for index in 0..<30 {
            guard let day = cal.date(byAdding: .day, value: index - 29, to: todayStart) else { continue }
            var tokens: Double? = 900_000 + Double((index * 137_917) % 1_400_000)
            if index == 10 || index == 24 { tokens = 0 }                       // 有记录的零日
            if index == 29 { tokens = 2_000_000 }                              // 今日（部分累计，较昨日当前项）
            if index == 28 { tokens = 1_000_000 }                              // 昨日（较昨日基准）
            if CommandLine.arguments.contains("--preview-daily-gaps"), index == 3 || index == 4 || index == 17 {
                tokens = nil                                                   // 缺失日（缺口）
            }
            if CommandLine.arguments.contains("--preview-daily-insufficient"), index < 25 {
                tokens = nil                                                   // 仅近 5 日有记录 → 较前 7 天数据不足
            }
            if CommandLine.arguments.contains("--preview-daily-basezero") {
                if index == 28 { tokens = 0 }                                  // 基期 0 → 「新增 N」
            }
            buckets.append(GLMDayBucket(day: day, tokens: tokens))
        }
        return buckets
    }

    // MARK: - 面板组装（2026-11-21 Stage 2：快照驱动的全量/逐卡双路径）
    //
    // 全量装配 buildPanel(with:) 与逐卡增量 applyPanelSnapshot 共用同一组 make*Card
    // 组装函数、且一律从 GLMPanelSnapshot 渲染：杜绝「全量读原始状态、增量读快照」
    // 的两套口径漂移。原始 Date 已在快照构造时转为展示文案，组装函数不再触碰时间。

    private var panelContentWidth: CGFloat { CommandLine.arguments.contains("--preview-narrow") ? 280 : 340 }

    /// 参与焦点恢复/键盘链定位的稳定标识前缀（GLMRole.* 为统一命名，其余为既有回归依赖的标识）
    private static let panelFocusStablePrefixes = ["GLMRole.", "SpeedPeriod.", "CachePeriod.", "SpeedCollapse", "CacheCollapse", "GLMConnectionTitle"]

    private func buildPanel() {
        buildPanel(with: currentPanelSnapshot())
    }

    /// 全量装配：拆掉 root 内容树整体重装（Stage 1 语义），结构变化与首次配置走这里。
    private func buildPanel(with s: GLMPanelSnapshot) {
        let restoreHistoryFocus = historyCanvasForFocus.map { canvas in
            canvas.window?.firstResponder === canvas
        } ?? false
        historyCanvasForFocus = nil
        let savedFocusRole = capturePanelFocusRole()
        let savedOffset = activeScroll?.contentView.bounds.origin ?? .zero
        let root = panelRoot
        for view in root.arrangedSubviews { root.removeArrangedSubview(view); view.removeFromSuperview() }
        root.orientation = .vertical; root.alignment = .centerX; root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        root.translatesAutoresizingMaskIntoConstraints = false
        if s.showingCardSettings {
            // 设置页原位替换内容区：不新增窗口，header/footer 与凭据恢复入口保持公共路径
            // 修改即时更新内存布局并（非 preview）保存，开关/排序只刷新表格行，不重建整个 editor
            let editor = GLMCardSettingsView(layout: s.layout,
                onChange: { [weak self] updated in
                    guard let self else { return }
                    self.panelLayout = updated
                    self.persistPanelLayout()
                },
                onDone: { [weak self] in self?.finishCardSettings() })
            addToRoot(editor, in: root)
        } else {
            // 更新进行中：原按钮位置换成进度行（重开面板也在此恢复）；空闲时才显示更新按钮
            if s.updateProgressActive { addToRoot(UpdateProgressRowView(), in: root) }
            else if let confirmation = s.updateConfirmation { addToRoot(makeUpdateConfirmation(tag: confirmation.tag, notes: confirmation.notes, width: panelContentWidth - 32), in: root) }
            else if s.updateButtonVisible { addToRoot(panelButton("⬆ 新版本可用，点击更新", #selector(onUpdateApp), prominent: true), in: root) }

            // 连接恢复（自动连接恢复特性）：统一判定授权/不可用并给出单一「修复连接」入口
            if s.recoveryAction != .none {
                let instruction = s.recoveryAction == .unlock
                    ? "连接需要系统授权，修复后恢复自动读取"
                    : "自动读取暂不可用，应用会继续重试；可修复连接使用备用来源"
                addToRoot(panelLabel(instruction, color: .systemOrange), in: root)
                let repair = panelButton("修复连接", #selector(onRepairConnection), prominent: true)
                repair.identifier = NSUserInterfaceItemIdentifier("GLMRole.repair")
                addToRoot(repair, in: root)
            }
            // 九张内容卡按快照布局的 visibleOrder 安装（自定义排序必须生效；全部隐藏时给可恢复空态）
            let builtCards = s.layout.visibleOrder.map { makeCard($0, s) }
            if builtCards.isEmpty {                let emptyCard = GLMPanelCard()
                emptyCard.identifier = NSUserInterfaceItemIdentifier("GLMPanelEmptyState")
                addToRoot(emptyCard, in: root)
                addCardContent(panelLabel("卡片已全部隐藏，可通过右上角 ⚙ 设置菜单恢复。", color: .secondaryLabelColor), to: emptyCard)
                addCardContent(panelButton("恢复默认卡片布局", #selector(restoreDefaultPanelLayout)), to: emptyCard)
            } else {
                for card in builtCards { addToRoot(card, in: root) }
            }
        }
        let header = makePanelHeader(s)
        let scroll = panelScroll
        activeScroll = scroll
        let footer = makePanelFooter(s)
        if !panelConfigured {
            let container = GLMPanelRootView(); container.translatesAutoresizingMaskIntoConstraints = false
            // ⌘Q 兜底接线（底栏退出按钮已移除）：preview/自检共用该容器，行为一致
            container.quitHandler = { [weak self] in self?.onQuit() }
            container.wantsLayer = true
            container.layer?.cornerRadius = 16
            container.layer?.masksToBounds = true
            panelEffect.frame = container.bounds
            panelEffect.autoresizingMask = [.width, .height]
            panelEffect.material = .popover
            panelEffect.blendingMode = .behindWindow
            panelEffect.state = .active
            container.addSubview(panelEffect)
            panelBackground.frame = container.bounds
            panelBackground.autoresizingMask = [.width, .height]
            panelBackground.wantsLayer = true
            container.addSubview(panelBackground)
            applyBackgroundStyle()
            let headerLine = panelSeparator(); let footerLine = panelSeparator()
            for v in [panelHeaderSlot, headerLine, scroll, footerLine, panelFooterSlot] { v.translatesAutoresizingMaskIntoConstraints = false; container.addSubview(v) }
            scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
            // 固定 overlay 滚动条：legacy 滚动条样式下出现/消失会让文档宽度抖动（370↔362），
            // 引发 Popover 重新定位 ±1pt 漂移（面板高度随每日用量增加后更常越过滚动阈值）
            scroll.scrollerStyle = .overlay
            scroll.documentView = root
            NSLayoutConstraint.activate([
                root.topAnchor.constraint(equalTo: scroll.contentView.topAnchor), root.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor), root.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
                panelHeaderSlot.topAnchor.constraint(equalTo: container.topAnchor, constant: 12), panelHeaderSlot.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16), panelHeaderSlot.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
                headerLine.topAnchor.constraint(equalTo: panelHeaderSlot.bottomAnchor, constant: 12), headerLine.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16), headerLine.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
                scroll.topAnchor.constraint(equalTo: headerLine.bottomAnchor), scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                footerLine.topAnchor.constraint(equalTo: scroll.bottomAnchor), footerLine.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16), footerLine.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
                panelFooterSlot.topAnchor.constraint(equalTo: footerLine.bottomAnchor, constant: 8), panelFooterSlot.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16), panelFooterSlot.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16), panelFooterSlot.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12)])
            panelController.view = container
            if !preview || previewPopover { popover.contentViewController = panelController }
            panelConfigured = true
        }
        panelInstall(header, in: panelHeaderSlot)
        panelInstall(footer, in: panelFooterSlot)
        if !s.showingCardSettings { wirePanelFocusChain(s) }
        root.layoutSubtreeIfNeeded(); footer.layoutSubtreeIfNeeded()
        finishPanelLayout(savedOffset: savedOffset, reason: "rebuild")
        if restoreHistoryFocus, let canvas = historyCanvasForFocus {
            canvas.window?.makeFirstResponder(canvas)
        }
        restorePanelFocus(savedFocusRole)
        // 快照基准与计数器：树与快照在此对齐（面板关闭期间的变化由 rebuildPanel/togglePanel 补建）
        lastPanelSnapshot = s
        panelDirty = false
        panelRebuildCount += 1
        for view in panelRoot.arrangedSubviews {
            guard let raw = view.identifier?.rawValue, raw.hasPrefix("GLMPanelCard."),
                  let id = GLMPanelCardID(rawValue: String(raw.dropFirst("GLMPanelCard.".count))) else { continue }
            panelCardRefreshCounts[id, default: 0] += 1
        }
        tracePopover("rebuild")
    }

    /// L2 逐卡增量：无结构变化时只替换内容子快照变化的卡（保留卡片容器与未变卡）、
    /// 头/底按需原位重建；随后统一重算高度并恢复滚动位置与焦点。结构变化仍整棵重算。
    private func applyPanelSnapshot(_ new: GLMPanelSnapshot) {
        guard let old = lastPanelSnapshot, !old.containsStructuralChange(to: new) else {
            buildPanel(with: new)
            return
        }
        let savedOffset = activeScroll?.contentView.bounds.origin ?? .zero
        let savedFocusRole = capturePanelFocusRole()
        var changed = false
        for id in GLMPanelCardID.allCases where old.cardDiffers(from: new, id: id) {
            if replacePanelCard(id, with: new) { changed = true }
        }
        if old.planTier != new.planTier || old.planPillTooltip != new.planPillTooltip || old.accountEmail != new.accountEmail {
            panelInstall(makePanelHeader(new), in: panelHeaderSlot)
            changed = true
        }
        // 底栏：消息行/更新时间/在飞位/主额度失败行任一变化即原位重建。
        // lastAttemptText 已无视觉载体（时间口径改成功时间），移出条件避免每分钟
        // 一次无视觉重建在分钟边界冲掉按钮悬停高亮；字段保留供诊断/status.json。
        if old.updateMessage != new.updateMessage
            || old.quotaLastOKText != new.quotaLastOKText || old.refreshInFlight != new.refreshInFlight
            || old.quota.week.errorLine != new.quota.week.errorLine {
            panelInstall(makePanelFooter(new), in: panelFooterSlot)
            changed = true
        }
        lastPanelSnapshot = new
        panelDirty = false
        guard changed else { return }
        if !new.showingCardSettings { wirePanelFocusChain(new) }
        restorePanelFocus(savedFocusRole)
        finishPanelLayout(savedOffset: savedOffset, reason: "update")
    }

    /// 原位替换单张卡：同位置插入新卡、解除旧卡对 root 的宽度约束；返回是否发生替换。
    @discardableResult
    private func replacePanelCard(_ id: GLMPanelCardID, with s: GLMPanelSnapshot) -> Bool {
        guard let index = panelRoot.arrangedSubviews.firstIndex(where: { $0.identifier?.rawValue == "GLMPanelCard.\(id.rawValue)" }),
              let oldCard = panelRoot.arrangedSubviews[index] as? GLMPanelCard else { return false }
        let newCard = makeCard(id, s)
        for constraint in panelRoot.constraints
        where (constraint.firstItem as? NSView) === oldCard || (constraint.secondItem as? NSView) === oldCard {
            constraint.isActive = false
        }
        panelRoot.removeArrangedSubview(oldCard)
        oldCard.removeFromSuperview()
        panelRoot.insertArrangedSubview(newCard, at: index)
        newCard.widthAnchor.constraint(equalTo: panelRoot.widthAnchor, constant: -32).isActive = true
        panelCardRefreshCounts[id, default: 0] += 1
        return true
    }

    private func makeCard(_ id: GLMPanelCardID, _ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card: GLMPanelCard
        switch id {
        case .quota: card = makeQuotaCard(s)
        case .peak: card = makePeakCard(s)
        case .resetCards: card = makeResetCardsCard(s)
        case .usage: card = makeUsageCard(s)
        case .daily: card = makeDailyCard(s)
        case .cycle: card = makeCycleCard(s)
        case .history: card = makeHistoryCard(s)
        case .mcp: card = makeMCPCard(s)
        case .speed: card = makeSpeedCard(s)
        case .cache: card = makeCacheCard(s)
        }
        card.identifier = NSUserInterfaceItemIdentifier("GLMPanelCard.\(id.rawValue)")
        return card
    }

    /// 逐卡替换/重开面板后的焦点恢复：按稳定标识在新树中找回等价视图。
    /// 替换后旧视图 window == nil，必须在新树里找，而不是保存视图引用。
    private func capturePanelFocusRole() -> String? {
        guard let window = panelController.view.window else { return nil }
        var view = window.firstResponder as? NSView
        while let current = view {
            if let raw = current.identifier?.rawValue,
               Self.panelFocusStablePrefixes.contains(where: { raw.hasPrefix($0) }) {
                return raw
            }
            view = current.superview
        }
        return nil
    }

    private func restorePanelFocus(_ role: String?) {
        guard let role, let window = panelController.view.window else { return }
        if let target = findPanelView(panelController.view, identifier: role), window.firstResponder !== target {
            window.makeFirstResponder(target)
        }
    }

    private func findPanelView(_ root: NSView, identifier raw: String) -> NSView? {
        if root.identifier?.rawValue == raw { return root }
        for child in root.subviews { if let found = findPanelView(child, identifier: raw) { return found } }
        return nil
    }

    /// 动态 key view 链：按 panelLayout.visibleOrder 在当前树中定位「板块标题 → 柱图」
    /// 并按可见顺序显式连接（逐卡替换后同样调用，链里不留旧视图）。
    private func wirePanelFocusChain(_ s: GLMPanelSnapshot) {
        var chain: [NSView] = []
        func cardView(_ id: GLMPanelCardID) -> NSView? {
            panelRoot.arrangedSubviews.first { $0.identifier?.rawValue == "GLMPanelCard.\(id.rawValue)" }
        }
        for id in s.layout.visibleOrder {
            guard let card = cardView(id) else { continue }
            switch id {
            case .usage:
                if let toggle = findPanelView(card, identifier: "GLMRole.usage.section") { chain.append(toggle) }
            case .daily:
                if let toggle = findPanelView(card, identifier: "GLMRole.daily.toggle") { chain.append(toggle) }
                if s.structure.dailyExpanded, let canvas = findPanelView(card, identifier: "GLMRole.daily.canvas") { chain.append(canvas) }
            case .cycle:
                if let toggle = findPanelView(card, identifier: "GLMRole.cycle.toggle") { chain.append(toggle) }
                if s.structure.cycleExpanded, let canvas = findPanelView(card, identifier: "GLMRole.cycle.canvas") { chain.append(canvas) }
            case .history:
                if let toggle = findPanelView(card, identifier: "GLMRole.history.section") { chain.append(toggle) }
                if s.structure.historyExpanded, let canvas = findPanelView(card, identifier: "GLMRole.history.canvas") { chain.append(canvas) }
            case .mcp:
                if let toggle = findPanelView(card, identifier: "GLMRole.mcp.section") { chain.append(toggle) }
            case .quota, .peak, .resetCards, .speed, .cache:
                break // 其他卡片内现有按钮继续由 AppKit 按几何与控件策略处理
            }
        }
        for (current, next) in zip(chain, chain.dropFirst()) {
            current.nextKeyView = next
        }
    }

    /// 面板高度/Popover 尺寸/滚动位置/预览窗口的统一收尾（全量与逐卡路径共用）。
    /// 量化为偶数点：Popover 顶部锚定状态栏，高度奇偶变化会让 AppKit 重新取整 ±1pt。
    private func finishPanelLayout(savedOffset: CGPoint, reason: String) {
        let root = panelScroll.documentView ?? panelRoot
        root.layoutSubtreeIfNeeded()
        panelFooterSlot.subviews.first?.layoutSubtreeIfNeeded()
        let maxHeight = (statusItem.button?.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        // --preview-screenshot（预览窗口）不受屏幕高度截断：离线预览矩阵需完整渲染
        // scroll 以下的底部卡片（额度周期回顾/MCP）；窗口可超屏，离屏缓存渲染不受影响。
        let screenshotFull = preview && CommandLine.arguments.contains("--preview-screenshot") && !previewPopover
        let footerHeight = panelFooterSlot.subviews.first?.fittingSize.height ?? 0
        let rawHeight = screenshotFull
            ? max(250, root.fittingSize.height + footerHeight + 78)
            : min(maxHeight * 0.82, max(250, root.fittingSize.height + footerHeight + 78))
        let height = (rawHeight / 2).rounded(.down) * 2
        let desiredSize = NSSize(width: panelContentWidth, height: height)
        // 展开/收起明细时也更新已打开的 Popover；超过最大高度后仍由 scroll view 承接。
        panelController.preferredContentSize = desiredSize
        if !preview || previewPopover {
            popover.contentSize = desiredSize
            panelController.view.layoutSubtreeIfNeeded()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let scroll = self.panelScroll
            scroll.layoutSubtreeIfNeeded()
            let maxY = max(0, root.frame.height - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(maxY, max(0, savedOffset.y))))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        if preview && !previewPopover {
            if previewWindow == nil {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: panelContentWidth, height: height), styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.title = "GLM 用量 · 假数据预览"; window.isReleasedWhenClosed = false; previewWindow = window
                window.contentViewController = panelController
            }
            previewWindow?.setContentSize(desiredSize)
        }
        tracePopover(reason)
    }

    // MARK: 组装公共件

    /// root（文档栈）安装：加入排列并约束与内容等宽。
    private func addToRoot(_ view: NSView, in root: NSStackView) {
        root.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32).isActive = true
    }

    /// 头/底槽位安装：整体替换槽内视图并四边钉住。
    private func panelInstall(_ view: NSView, in slot: NSView) {
        for old in slot.subviews { old.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false; slot.addSubview(view)
        NSLayoutConstraint.activate([view.topAnchor.constraint(equalTo: slot.topAnchor), view.bottomAnchor.constraint(equalTo: slot.bottomAnchor), view.leadingAnchor.constraint(equalTo: slot.leadingAnchor), view.trailingAnchor.constraint(equalTo: slot.trailingAnchor)])
    }

    private func addCardContent(_ v: NSView, to card: GLMPanelCard) {
        card.content.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: card.content.widthAnchor).isActive = true
    }

    private func panelLabel(_ text: String, size: CGFloat = 11, bold: Bool = false, color: NSColor = .labelColor) -> NSTextField {
        let f = NSTextField(wrappingLabelWithString: text); f.font = .systemFont(ofSize: size, weight: bold ? .semibold : .regular); f.textColor = color
        f.lineBreakMode = .byWordWrapping; f.maximumNumberOfLines = 0; return f
    }

    private func panelRow() -> NSStackView { let r = NSStackView(); r.orientation = .horizontal; r.alignment = .centerY; r.spacing = 4; return r }

    private func panelSpacer() -> NSView {
        let v = NSView(); v.setContentHuggingPriority(.init(1), for: .horizontal); v.setContentCompressionResistancePriority(.init(1), for: .horizontal); return v
    }

    private func panelSymbol(_ name: String, color: NSColor = GLMPeakTint.accent) -> NSImageView {
        let v = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage()); v.contentTintColor = color
        v.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular); v.setContentHuggingPriority(.required, for: .horizontal); return v
    }

    private func panelSeparator() -> NSBox { let line = NSBox(); line.boxType = .separator; line.heightAnchor.constraint(equalToConstant: 1).isActive = true; return line }

    private func panelButton(_ title: String, _ action: Selector, prominent: Bool = false) -> GLMPanelAction {
        let b = GLMPanelAction(title: title, target: self, action: action); b.isBordered = false; b.focusRingType = .default; b.wantsLayer = true; b.layer?.cornerRadius = 6; b.prominent = prominent
        b.attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: prominent
                ? NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .black : .white }
                : NSColor.labelColor,
            .font: NSFont.systemFont(ofSize: 12, weight: prominent ? .semibold : .regular)
        ])
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: prominent ? 30 : 26).isActive = true
        return b
    }

    /// 板块标题行（整行可点展开/收起）；role 提供稳定标识供键盘链与焦点恢复定位。
    private func panelSection(_ title: String, icon: String, expanded: Bool, action: Selector, role: String) -> NSView {
        let header = panelRow(); header.spacing = 6; header.addArrangedSubview(panelSymbol(icon)); header.addArrangedSubview(panelLabel(title, size: 12, bold: true)); header.addArrangedSubview(panelSpacer())
        let arrow = NSImageView(image: NSImage(systemSymbolName: expanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil) ?? NSImage())
        arrow.contentTintColor = .secondaryLabelColor; arrow.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
        arrow.widthAnchor.constraint(equalToConstant: 24).isActive = true; arrow.heightAnchor.constraint(equalToConstant: 22).isActive = true; header.addArrangedSubview(arrow)
        let item = GLMPanelAction(title: "", target: self, action: action)
        item.isBordered = false; item.wantsLayer = true; item.layer?.cornerRadius = 6
        item.identifier = NSUserInterfaceItemIdentifier("GLMRole.\(role)")
        let actionTitle = (expanded ? "收起" : "展开") + title
        item.setAccessibilityLabel(actionTitle)
        item.toolTip = actionTitle
        header.translatesAutoresizingMaskIntoConstraints = false; item.addSubview(header)
        NSLayoutConstraint.activate([header.leadingAnchor.constraint(equalTo: item.leadingAnchor), header.trailingAnchor.constraint(equalTo: item.trailingAnchor), header.centerYAnchor.constraint(equalTo: item.centerYAnchor)])
        item.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return item
    }

    // MARK: 逐卡组装（一律从快照渲染）

    private func makeQuotaCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = GLMPanelCard()
        card.content.spacing = 6
        // 卡片标题行（CodexUsage 同款布局、自家绿色系）：图标+标题居左，「重置时间」列头居右
        let quotaHead = panelRow()
        quotaHead.spacing = 6
        quotaHead.addArrangedSubview(panelSymbol("stopwatch"))
        quotaHead.addArrangedSubview(panelLabel("用量进度", size: 12, bold: true))
        quotaHead.addArrangedSubview(panelSpacer())
        let resetHeading = panelLabel("重置时间", size: 10, color: .secondaryLabelColor)
        resetHeading.alignment = .right
        quotaHead.addArrangedSubview(resetHeading)
        addCardContent(quotaHead, to: card)

        func quota(_ name: String, _ w: GLMPanelSnapshot.QuotaCard.Window) {
            let group = GLMPanelStack()
            group.orientation = .vertical
            group.alignment = .leading
            group.spacing = 4
            func addToGroup(_ view: NSView) {
                group.addArrangedSubview(view)
                view.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
            }

            // 周期、百分比、进度条与重置时间共用一行，避免为进度条额外占用一行高度。
            let heading = panelRow()
            heading.spacing = 4
            let title = panelLabel(name, size: 11, bold: true)
            title.widthAnchor.constraint(equalToConstant: 36).isActive = true
            heading.addArrangedSubview(title)
            // 颜色档与进度条填充由同一量化判别值反解（band = 取整百分比、fill = 0.5% 档位）
            let ratio: Double? = w.bandPercent >= 0 ? Double(w.bandPercent) / 100 : nil
            let pct = panelLabel(w.percentText, size: 14, bold: true, color: GLMRemainingColor.color(ratio))
            pct.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
            // 列宽按最宽展示值 "100%" 的实测渲染宽（40.89pt）取整，40pt 会折成 "100"/"%" 两行
            pct.widthAnchor.constraint(equalToConstant: 46).isActive = true
            heading.addArrangedSubview(pct)
            let bar = GLMQuotaBar(w.barFill.map { Double($0) / 200 })
            bar.widthAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
            heading.addArrangedSubview(bar)
            // 重置时间与「5 小时」标签同字号（11pt，实测最长 "12-06 周六 13:46" 95.1pt）
            let reset = panelLabel(w.resetText, size: 11, bold: true)
            reset.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            reset.alignment = .right
            reset.lineBreakMode = .byTruncatingTail
            reset.maximumNumberOfLines = 1
            reset.widthAnchor.constraint(equalToConstant: 100).isActive = true
            reset.setContentCompressionResistancePriority(.required, for: .horizontal)
            heading.addArrangedSubview(reset)
            addToGroup(heading)

            // 余量和所有异常文本独占卡片全宽，不参与右侧时间列的宽度竞争。
            if let line = w.remainingLine { addToGroup(panelLabel(line, color: .secondaryLabelColor)) }
            else { addToGroup(panelLabel("暂无数据", color: .secondaryLabelColor)) }
            if let line = w.lastOKLine { addToGroup(panelLabel(line, color: .secondaryLabelColor)) }
            else if let line = w.errorLine { addToGroup(panelLabel(line, color: .systemRed)) }
            if let line = w.warningLine { addToGroup(panelLabel(line, color: .systemOrange)) }
            if let line = w.staleLine { addToGroup(panelLabel(line, color: .systemOrange)) }
            addCardContent(group, to: card)
        }
        quota("5 小时", s.quota.fiveHour)
        if let fiveHourGroup = card.content.arrangedSubviews.last {
            card.content.setCustomSpacing(10, after: fiveHourGroup)
        }
        quota("7 天", s.quota.week)
        if s.quota.subscriptionLine != nil || s.quota.subscriptionErrorLine != nil || s.quota.subscriptionStaleLine != nil {
            addCardContent(panelSeparator(), to: card)
        }
        if let line = s.quota.subscriptionLine { addCardContent(panelLabel(line, color: .secondaryLabelColor), to: card) }
        if let line = s.quota.subscriptionErrorLine { addCardContent(panelLabel(line, color: .systemRed), to: card) }
        else if let line = s.quota.subscriptionStaleLine { addCardContent(panelLabel(line, color: .systemOrange), to: card) }
        return card
    }

    private func makePeakCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = GLMPanelCard()
        let p = s.peak
        // 峰谷卡＝极简状态条：标题+状态胶囊一行，折扣与下次切换一行；限时活动行沿用旧版追加在下方。
        let peakTitle = panelRow(); peakTitle.spacing = 6
        peakTitle.addArrangedSubview(panelSymbol("clock"))
        peakTitle.addArrangedSubview(panelLabel("峰谷状态", size: 12, bold: true))
        peakTitle.addArrangedSubview(panelSpacer())
        peakTitle.addArrangedSubview(GLMPeakBadge(isPeak: p.isPeak, text: p.badge))
        card.content.addArrangedSubview(peakTitle); peakTitle.widthAnchor.constraint(equalTo: card.content.widthAnchor).isActive = true
        card.content.setCustomSpacing(5, after: peakTitle)
        // 折扣组基线对齐读作一个短语；右列右对齐，标签弱、时间强调但低于折扣
        let discountGroup = NSStackView(views: [
            panelLabel(p.discount, size: 18, bold: true, color: p.isPeak ? .labelColor : GLMPeakTint.accent),
            panelLabel("积分消耗", size: 10.5, color: .secondaryLabelColor)])
        discountGroup.orientation = .horizontal; discountGroup.alignment = .firstBaseline; discountGroup.spacing = 5
        let nextTime = panelLabel(p.nextTime, size: 12.5, bold: true)
        nextTime.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        nextTime.setContentCompressionResistancePriority(.required, for: .horizontal)
        let nextGroup = NSStackView(views: [panelLabel(p.nextLabel, size: 10, color: .secondaryLabelColor), nextTime])
        nextGroup.orientation = .vertical; nextGroup.alignment = .trailing; nextGroup.spacing = 1.5
        let peakInfoRow = panelRow(); peakInfoRow.spacing = 4
        peakInfoRow.addArrangedSubview(discountGroup)
        peakInfoRow.addArrangedSubview(panelSpacer())
        peakInfoRow.addArrangedSubview(nextGroup)
        addCardContent(peakInfoRow, to: card)
        return card
    }

    private func makeResetCardsCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = GLMPanelCard()
        let cardHead = panelRow(); cardHead.spacing = 6; cardHead.addArrangedSubview(panelSymbol("calendar")); cardHead.addArrangedSubview(panelLabel("重置卡", size: 12, bold: true))
        if let countText = s.resetCards.countText {
            let countLabel = panelLabel(countText, size: 12, bold: true, color: GLMPeakTint.accent)
            countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            countLabel.setAccessibilityLabel("\(countText.dropFirst()) 张可用重置卡")
            cardHead.addArrangedSubview(countLabel)
        }
        // 「🎫 使用重置卡」按钮（图标+文字，表意=消耗一张卡）：一类卡可用直接确认，两类都有先选类型，无卡提示；使用中不可点
        let resetBtn = GLMPanelAction(title: "使用重置卡", target: self, action: #selector(onResetCardIcon(_:)))
        resetBtn.isBordered = false
        resetBtn.focusRingType = .default
        resetBtn.subtleBackground = true
        resetBtn.wantsLayer = true
        resetBtn.layer?.cornerRadius = 6
        resetBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 86).isActive = true
        resetBtn.image = NSImage(systemSymbolName: "ticket.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        resetBtn.imagePosition = .imageLeft
        resetBtn.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        resetBtn.contentTintColor = .secondaryLabelColor
        resetBtn.heightAnchor.constraint(equalToConstant: 20).isActive = true
        resetBtn.identifier = NSUserInterfaceItemIdentifier("GLMRole.reset.use")
        resetBtn.isEnabled = s.resetCards.useButtonEnabled
        resetBtn.toolTip = s.resetCards.useButtonEnabled ? "使用一张重置卡，立即重置对应额度窗口" : "重置卡使用中…"
        resetBtn.setAccessibilityLabel(s.resetCards.useButtonEnabled ? "使用重置卡" : "重置卡使用中")
        cardHead.addArrangedSubview(panelSpacer())
        if !s.resetCards.loginUnsupported { cardHead.addArrangedSubview(resetBtn) }
        card.content.addArrangedSubview(cardHead); cardHead.widthAnchor.constraint(equalTo: card.content.widthAnchor).isActive = true
        if s.resetCards.loginUnsupported {
            addCardContent(panelLabel(s.resetCards.emptyText ?? "请在 ZCode 的「使用统计 → 编程套餐」查看和使用", color: .secondaryLabelColor), to: card)
        } else if let empty = s.resetCards.emptyText {
            let l = panelLabel(empty, color: .secondaryLabelColor)
            card.content.addArrangedSubview(l); l.widthAnchor.constraint(equalTo: card.content.widthAnchor).isActive = true
        } else {
            for row in s.resetCards.rows {
                let line = panelRow()
                let nameLabel = panelLabel(row.name, color: .secondaryLabelColor)
                nameLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
                let detailLabel = panelLabel(row.detail, color: row.warning ? .systemOrange : .labelColor)
                detailLabel.alignment = .right
                detailLabel.maximumNumberOfLines = 1
                detailLabel.lineBreakMode = .byTruncatingTail
                line.addArrangedSubview(nameLabel)
                line.addArrangedSubview(panelSpacer())
                line.addArrangedSubview(detailLabel)
                card.content.addArrangedSubview(line)
                line.widthAnchor.constraint(equalTo: card.content.widthAnchor).isActive = true
            }
        }
        for line in s.resetCards.errorLines {
            let l = panelLabel(line, color: .systemRed)
            card.content.addArrangedSubview(l); l.widthAnchor.constraint(equalTo: card.content.widthAnchor).isActive = true
        }
        return card
    }

    private func makeUsageCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = GLMPanelCard()
        card.content.spacing = 4
        let inner = panelContentWidth - 32
        let usageSection = panelSection("用量情况", icon: "square.stack.3d.up.fill",
                                        expanded: s.structure.tokenExpanded, action: #selector(toggleToken), role: "usage.section")
        addCardContent(usageSection, to: card)
        let windows: [(String, GLMPanelSnapshot.UsageCard.Window)] = [
            ("今日", s.usage.today), ("近 7 天", s.usage.sevenDays), ("近 30 天", s.usage.thirtyDays)]
        func tableCells(_ values: [String], header: Bool, modelDetail: Bool = false) -> NSStackView {
            let r = panelRow(); r.spacing = 4
            // 三列与两个间距填满卡片内容宽；展开指示仍保留在行首。
            let tableWidth = inner - GLMPanelCard.contentInset * 2 - 8
            // 明细行将调用次数列之前的空间更多留给模型名；Token 右边缘保持与汇总行对齐。
            let widths = modelDetail
                ? [tableWidth * 0.46, tableWidth * 0.20, tableWidth * 0.34]
                : [tableWidth * 0.32, tableWidth * 0.34, tableWidth * 0.34]
            for (index, text) in values.enumerated() {
                let color: NSColor = header || modelDetail ? .secondaryLabelColor : (index == 1 ? GLMPeakTint.accent : .labelColor)
                let f = panelLabel(text, size: header ? 10 : 11, bold: !header && !modelDetail && index > 0, color: color)
                if index > 0 { f.alignment = .right }
                if modelDetail {
                    f.maximumNumberOfLines = 1
                    f.lineBreakMode = index == 0 ? .byTruncatingMiddle : .byTruncatingTail
                    if index == 0 { f.toolTip = text }
                    if index == 1 { f.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular) }
                }
                if modelDetail && index == 0 {
                    let cell = panelRow(); cell.spacing = 0
                    cell.widthAnchor.constraint(equalToConstant: widths[index]).isActive = true
                    let indent = panelSpacer(); indent.widthAnchor.constraint(equalToConstant: 12).isActive = true
                    f.widthAnchor.constraint(equalToConstant: widths[index] - 12).isActive = true
                    cell.addArrangedSubview(indent); cell.addArrangedSubview(f); r.addArrangedSubview(cell)
                } else {
                    f.widthAnchor.constraint(equalToConstant: widths[index]).isActive = true
                    r.addArrangedSubview(f)
                }
            }
            return r
        }
        if s.structure.tokenExpanded {
            let tableHeader = tableCells(["周期", "Token", "调用次数"], header: true)
            addCardContent(tableHeader, to: card)
            // 参考 CodexUsage：普通汇总行紧凑排列，展开的明细组末留出间隔。
            var previous: NSView? = tableHeader
            var previousEndsGroup = false
            func tighten(after view: NSView?, gap: CGFloat) {
                if let view = view { card.content.setCustomSpacing(gap, after: view) }
            }
            for (index, window) in windows.enumerated() {
                let (name, stats) = window
                let models = stats.models
                let expanded = s.structure.modelExpandedWindows.contains(index)
                // 折叠指示符在行首（周期名前缀，CodexUsage 同款）；无明细不加
                let nameLabel = models.isEmpty ? name : (expanded ? "⌄ " : "› ") + name
                let cells = tableCells([nameLabel, stats.totalTokensText, stats.totalCallsText], header: false)
                let item = GLMPanelAction(title: "", target: self, action: #selector(toggleModels(_:)))
                item.isBordered = false; item.wantsLayer = true; item.layer?.cornerRadius = 5; item.tag = index
                item.identifier = NSUserInterfaceItemIdentifier("GLMRole.usage.window.\(index)")
                item.isEnabled = !models.isEmpty
                let summary = "\(name)，Token \(stats.totalTokensText == "--" ? "暂无数据" : stats.totalTokensText)，调用 \(stats.totalCallsText == "--" ? "暂无数据" : stats.totalCallsText) 次"
                item.setAccessibilityLabel(summary + (models.isEmpty ? "，无模型明细" : "，\(expanded ? "收起" : "展开")模型明细"))
                item.toolTip = models.isEmpty ? "暂无模型明细" : (expanded ? "收起模型明细" : "展开模型明细")
                cells.translatesAutoresizingMaskIntoConstraints = false; item.addSubview(cells)
                NSLayoutConstraint.activate([cells.leadingAnchor.constraint(equalTo: item.leadingAnchor), cells.centerYAnchor.constraint(equalTo: item.centerYAnchor)])
                item.heightAnchor.constraint(equalToConstant: 23).isActive = true
                addCardContent(item, to: card)
                tighten(after: previous, gap: previous === tableHeader ? 3 : (previousEndsGroup ? 8 : 4))
                previous = item
                previousEndsGroup = false
                if expanded {
                    for (modelIndex, model) in models.enumerated() {
                        let detail = tableCells([model.name, model.tokensText, ""], header: false, modelDetail: true)
                        detail.heightAnchor.constraint(equalToConstant: 20).isActive = true
                        addCardContent(detail, to: card)
                        tighten(after: previous, gap: 3)
                        previous = detail
                        previousEndsGroup = modelIndex == models.count - 1
                    }
                }
            }
        }
        for (_, stats) in windows {
            // 异常/过期行文案在快照构造期已带窗口名与前缀，这里只按存在性挑选渲染
            if let line = stats.lastOKLine { addCardContent(panelLabel(line, color: .secondaryLabelColor), to: card) }
            else if let line = stats.errorLine { addCardContent(panelLabel(line, color: .systemRed), to: card) }
            else if let line = stats.staleLine { addCardContent(panelLabel(line, color: .systemOrange), to: card) }
        }
        return card
    }

    private func makeDailyCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = GLMPanelCard()
        card.content.spacing = 6
        // 每日用量：标题、选中行、图表和比较条作为一个完整模块进入独立卡片。
        let dailySection = GLMDailyUsageSectionView(buckets: s.daily.buckets, selectedIndex: s.daily.selectedIndex,
                                                    expanded: s.structure.dailyExpanded, toggleTarget: self,
                                                    toggleAction: #selector(toggleDaily), pendingNote: s.daily.pendingNote) { [weak self] index in
            self?.dailySelectedIndex = index
            // 选中变化由区块视图原位呈现、不重建：快照基准必须同步树内实际选中，
            // 否则快照相等 ⇔ 渲染相等的前提被打破（重开面板时选中日重置会漏判为无变化）
            self?.lastPanelSnapshot?.daily.selectedIndex = index
        }
        addCardContent(dailySection, to: card)
        return card
    }

    /// 本周期额度分配（credits）：重置周期 7 天 × 实际/预设/动态三柱；
    /// 需要周额度窗口（limit/used/reset）与每日 credits 两个数据源齐备才有图。
    /// 上游 v1.6.0 逐卡增量架构：数据从快照读（currentPanelSnapshot 填充 s.cycle）。
    private func makeCycleCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = GLMPanelCard()
        card.content.spacing = 4
        let cycleSection = GLMCycleBudgetSectionView(budget: s.cycle.budget, hasData: s.cycle.hasData,
                                                     pendingNote: s.cycle.pendingNote, selectedIndex: s.cycle.selectedIndex,
                                                     expanded: s.structure.cycleExpanded, toggleTarget: self,
                                                     toggleAction: #selector(toggleCycle)) { [weak self] index in
            self?.cycleSelectedIndex = index
            // 选中变化由区块视图原位呈现、不重建：快照基准必须同步树内实际选中，
            // 否则快照相等 ⇔ 渲染相等的前提被打破（与每日用量卡同一口径）
            self?.lastPanelSnapshot?.cycle.selectedIndex = index
        }
        addCardContent(cycleSection, to: card)
        return card
    }

    private func makeHistoryCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = GLMPanelCard()
        card.content.spacing = 3
        let historyHeader = panelSection("额度周期回顾", icon: GLMPanelVisuals.historySymbol,
                                         expanded: s.structure.historyExpanded, action: #selector(toggleHistory), role: "history.section")
        addCardContent(historyHeader, to: card)
        if s.structure.historyExpanded {
            let historyView = GLMQuotaHistorySectionView(records: s.history.records, browser: s.history.browser,
                accent: GLMPeakTint.accent, pending: s.history.pending, status: s.history.status) { [weak self] browser, needsRebuild in
                guard let self = self else { return }
                self.historyBrowser = browser
                if needsRebuild {
                    self.rebuildPanel()
                } else {
                    // 选中变化原位呈现、不重建：同步快照基准（树内已展示新选中）
                    self.lastPanelSnapshot?.history.browser = browser
                }
            }
            historyCanvasForFocus = historyView.canvas
            historyView.canvas.identifier = NSUserInterfaceItemIdentifier("GLMRole.history.canvas")   // 稳定身份：焦点恢复/键盘链定位
            addCardContent(historyView, to: card)
        }
        return card
    }

    private func makeMCPCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = GLMPanelCard()
        card.content.spacing = 4
        let mcpSection = panelSection("MCP 工具（近 30 天）", icon: "square.stack.3d.up",
                                      expanded: s.structure.mcpExpanded, action: #selector(toggleMCP), role: "mcp.section")
        addCardContent(mcpSection, to: card)
        if let line = s.mcp.contentLine { addCardContent(panelLabel(line, color: .secondaryLabelColor), to: card) }
        if let line = s.mcp.lastOKLine { addCardContent(panelLabel(line, color: .secondaryLabelColor), to: card) }
        else if let line = s.mcp.errorLine { addCardContent(panelLabel(line, color: .systemRed), to: card) }
        else if let line = s.mcp.staleLine { addCardContent(panelLabel(line, color: .systemOrange), to: card) }
        return card
    }

    // 模型速度 / 缓存命中：同一份本机只读统计喂两张卡（周期选择相互独立、行样式拆列对齐）。
    private func statsPeriodSelector(_ current: GLMLocalModelStats.Period, prefix: String,
                                     action: Selector, cardName: String) -> NSView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        // P2 等宽：三钮统一 minWidth（「近 30 天」按钮自然宽实测 43，再留 pill 呼吸位 → 50，
        // 文字居中），切换周期时字重 regular/semibold 互换但宽度恒定，按钮零跳动。
        // 优先级 750（低于标题行文字的 900）：窄面板（--preview-narrow 280）标题行放不下时
        // 按钮先回落到自然宽，标题不折行。
        let itemMinWidth: CGFloat = 50
        for period in GLMLocalModelStats.Period.allCases {
            let item = GLMPanelAction(title: period.label, target: self, action: action)
            item.isBordered = false
            item.focusRingType = .default
            item.tag = period.rawValue
            item.identifier = NSUserInterfaceItemIdentifier("\(prefix).\(period.rawValue)")   // 既有回归依赖；亦为稳定焦点标识
            item.font = .systemFont(ofSize: 10, weight: period == current ? .semibold : .regular)
            item.contentTintColor = period == current ? GLMPeakTint.accent : .secondaryLabelColor
            item.subtleBackground = period == current   // P2 选中态：GLMPanelAction accent 18% pill
            item.wantsLayer = true
            item.layer?.cornerRadius = 9                // 高 18 的全圆角 pill，与 GLMPeakBadge 同语义
            item.heightAnchor.constraint(equalToConstant: 18).isActive = true
            let minWidth = item.widthAnchor.constraint(greaterThanOrEqualToConstant: itemMinWidth)
            minWidth.priority = .defaultHigh
            minWidth.isActive = true
            item.setAccessibilityLabel("\(cardName)周期\(period.label)")
            item.toolTip = "切换\(cardName)统计周期"
            stack.addArrangedSubview(item)
        }
        return stack
    }

    // 统计列宽（11pt monospacedDigit 实测自然宽 + 一档量级余量，保证当前数据与合理
    // 下一档都不截断）：速度列A 58 / 列B 54；缓存列A 58 / 列B 60。两卡列A同宽。
    private func statsLine(_ name: String, _ statA: String, _ statB: String,
                           aWidth: CGFloat, bWidth: CGFloat, boldName: Bool = false) -> NSView {
        let line = panelRow()
        let nameCell = panelLabel(name, bold: boldName)
        nameCell.lineBreakMode = .byTruncatingMiddle
        nameCell.maximumNumberOfLines = 1
        nameCell.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        nameCell.toolTip = name
        func statCell(_ text: String, width: CGFloat) -> NSTextField {
            let cell = panelLabel(text, color: .secondaryLabelColor)
            cell.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            cell.alignment = .right
            cell.lineBreakMode = .byTruncatingTail
            cell.maximumNumberOfLines = 1
            cell.setContentCompressionResistancePriority(.required, for: .horizontal)
            cell.widthAnchor.constraint(equalToConstant: width).isActive = true
            return cell
        }
        let columnA = statCell(statA, width: aWidth)
        let columnB = statCell(statB, width: bWidth)
        line.addArrangedSubview(nameCell)
        line.addArrangedSubview(panelSpacer())
        line.addArrangedSubview(columnA)
        line.setCustomSpacing(11, after: columnA)
        line.addArrangedSubview(columnB)
        return line
    }

    // 收起/展开按钮：独立小按钮。不能照抄每日图「整行可点」的 section 模式——
    // GLMPanelAction.hitTest 整体吞掉鼠标事件，会把标题行里的周期选择器一并吞掉；
    // chevron 形态与 section 标题行一致（chevron.up/down，次要色 10pt）。
    private func statsChevron(_ expanded: Bool, action: Selector, cardName: String, identifier: String) -> NSView {
        let item = GLMPanelAction(title: "", target: self, action: action)
        item.isBordered = false
        item.wantsLayer = true
        item.layer?.cornerRadius = 6
        item.identifier = NSUserInterfaceItemIdentifier(identifier)
        let icon = NSImageView(image: NSImage(systemSymbolName: expanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
        icon.translatesAutoresizingMaskIntoConstraints = false
        item.addSubview(icon)
        NSLayoutConstraint.activate([icon.centerXAnchor.constraint(equalTo: item.centerXAnchor),
                                     icon.centerYAnchor.constraint(equalTo: item.centerYAnchor)])
        item.widthAnchor.constraint(equalToConstant: 24).isActive = true
        item.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let actionTitle = (expanded ? "收起" : "展开") + cardName
        item.setAccessibilityLabel(actionTitle)
        item.toolTip = actionTitle
        return item
    }

    private func makeSpeedCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = GLMPanelCard()
        card.content.spacing = 4
        let speedHead = panelRow()
        speedHead.spacing = 6
        speedHead.addArrangedSubview(panelSymbol("speedometer"))
        let speedTitle = panelLabel("模型速度", size: 12, bold: true)
        // 窄面板（280）下周期选择器等宽后标题行变紧：标题单行截尾、压缩阻力 900 高于
        // 周期按钮 minWidth 的 750，空间不足时按钮先回落自然宽、标题最后才截断
        speedTitle.maximumNumberOfLines = 1
        speedTitle.lineBreakMode = .byTruncatingTail
        speedTitle.setContentCompressionResistancePriority(.init(900), for: .horizontal)
        speedHead.addArrangedSubview(speedTitle)
        speedHead.addArrangedSubview(panelSpacer())
        speedHead.addArrangedSubview(statsPeriodSelector(s.speed.period, prefix: "SpeedPeriod",
                                                         action: #selector(onSpeedPeriod(_:)), cardName: "模型速度"))
        speedHead.addArrangedSubview(statsChevron(s.structure.speedExpanded, action: #selector(toggleSpeed),
                                                  cardName: "模型速度", identifier: "SpeedCollapse"))
        addCardContent(speedHead, to: card)
        if let error = s.speed.errorLine {
            addCardContent(panelLabel(error, color: .systemOrange), to: card)   // 异常态，不静默置零
        } else if let line = s.speed.contentLine {
            addCardContent(panelLabel(line, color: .secondaryLabelColor), to: card)
        } else {
            for row in s.speed.rows {
                addCardContent(statsLine(row.name, row.statA, row.statB, aWidth: 58, bWidth: 54), to: card)
            }
        }
        return card
    }

    private func makeCacheCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = GLMPanelCard()
        card.content.spacing = 4
        let cacheHead = panelRow()
        cacheHead.spacing = 6
        cacheHead.addArrangedSubview(panelSymbol("arrow.triangle.2.circlepath"))
        let cacheTitle = panelLabel("缓存命中", size: 12, bold: true)
        cacheTitle.maximumNumberOfLines = 1
        cacheTitle.lineBreakMode = .byTruncatingTail
        cacheTitle.setContentCompressionResistancePriority(.init(900), for: .horizontal)
        cacheHead.addArrangedSubview(cacheTitle)
        cacheHead.addArrangedSubview(panelSpacer())
        cacheHead.addArrangedSubview(statsPeriodSelector(s.cache.period, prefix: "CachePeriod",
                                                         action: #selector(onCachePeriod(_:)), cardName: "缓存命中"))
        cacheHead.addArrangedSubview(statsChevron(s.structure.cacheExpanded, action: #selector(toggleCache),
                                                  cardName: "缓存命中", identifier: "CacheCollapse"))
        addCardContent(cacheHead, to: card)
        if let error = s.cache.errorLine {
            addCardContent(panelLabel(error, color: .systemOrange), to: card)
        } else if let line = s.cache.contentLine {
            addCardContent(panelLabel(line, color: .secondaryLabelColor), to: card)
        } else {
            for row in s.cache.rows {
                // 「整体」行 = 全模型合计命中率，置顶（计划 UI 规格）；
                // P3：仅名称 semibold 略强调（比模型行），数据列样式不变
                let isOverall = row.name == "整体"
                addCardContent(statsLine(row.name, row.statA, row.statB, aWidth: 58, bWidth: 60, boldName: isOverall), to: card)
            }
        }
        return card
    }

    // MARK: 头部 / 底部（快照渲染；增量路径按需原位重建）

    private func makePanelHeader(_ s: GLMPanelSnapshot) -> NSView {
        let inner = panelContentWidth - 32
        let header = panelRow(); header.spacing = 12
        let icon = NSImageView(image: NSApp.applicationIconImage); icon.widthAnchor.constraint(equalToConstant: 32).isActive = true; icon.heightAnchor.constraint(equalToConstant: 32).isActive = true; header.addArrangedSubview(icon)
        // 头部（PRD §2.1）：GLM 自己的图标 + 「GLM 用量」 + 独立套餐 badge（服务端名称，
        // 不硬编码、不按套餐换图标）；第二行仅当前 GLM 账号邮箱可靠可得时显示，否则整行
        // 隐藏不占空高。套餐到期仍在冻结区原位置显示。
        let headerText = GLMPanelStack(); headerText.orientation = .vertical; headerText.alignment = .leading; headerText.spacing = 2
        let titleRow = panelRow(); titleRow.spacing = 7
        let title = GLMPanelAction(title: "GLM 用量", target: self, action: #selector(onConnectPlan))
        title.isBordered = false; title.focusRingType = .default; title.alignment = .left
        title.font = .systemFont(ofSize: 15, weight: .bold)
        title.contentTintColor = .labelColor; title.cell?.lineBreakMode = .byTruncatingTail
        title.wantsLayer = true; title.layer?.cornerRadius = 4
        // 保留既有回归依赖的标识（--preview-connection-test 按它定位连接入口）
        title.identifier = NSUserInterfaceItemIdentifier("GLMConnectionTitle")
        title.toolTip = "连接设置（默认自动读取）"
        title.setAccessibilityLabel("GLM 用量，连接设置")
        title.heightAnchor.constraint(equalToConstant: 20).isActive = true
        title.setContentCompressionResistancePriority(.init(751), for: .horizontal)
        titleRow.addArrangedSubview(title)
        if let planName = s.planTier.title {
            let pillText = panelLabel(planName, size: 10, bold: true, color: s.planTier.foreground)
            pillText.lineBreakMode = .byTruncatingTail; pillText.maximumNumberOfLines = 1
            pillText.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            let pill = GLMPillBackground(); pill.translatesAutoresizingMaskIntoConstraints = false
            pill.radius = 9; pill.planTier = s.planTier; pill.toolTip = s.planPillTooltip ?? planName
            pill.addSubview(pillText); pillText.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                pill.heightAnchor.constraint(equalToConstant: 18),
                pillText.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                pillText.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 7), pillText.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -7)])
            pill.setContentCompressionResistancePriority(.required, for: .horizontal)
            pill.setContentHuggingPriority(.required, for: .horizontal)
            pill.widthAnchor.constraint(lessThanOrEqualToConstant: inner - 76 - 70).isActive = true
            titleRow.addArrangedSubview(pill)
        }
        headerText.addArrangedSubview(titleRow)
        titleRow.translatesAutoresizingMaskIntoConstraints = false
        if let email = s.accountEmail {
            let emailLabel = panelLabel(email, size: 11, color: .secondaryLabelColor)
            emailLabel.lineBreakMode = .byTruncatingMiddle; emailLabel.maximumNumberOfLines = 1
            emailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: inner - 76).isActive = true
            emailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            headerText.addArrangedSubview(emailLabel)
        }
        header.addArrangedSubview(headerText); headerText.translatesAutoresizingMaskIntoConstraints = false
        headerText.widthAnchor.constraint(equalToConstant: inner - 76).isActive = true
        header.addArrangedSubview(panelSpacer())
        // 右上角 ⚙ 设置入口（GLMPanelAction 自带 hover 灰底）：image-only、无 subtle/prominent
        // 走普通 hover 分支（labelColor 8%）；24×24 + cornerRadius 12 = 圆形 hover 底
        let settingsButton = GLMPanelAction(title: "", target: self, action: #selector(showPanelSettingsMenu(_:)))
        settingsButton.isBordered = false; settingsButton.focusRingType = .default
        settingsButton.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "面板设置")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        settingsButton.imagePosition = .imageOnly
        settingsButton.contentTintColor = .secondaryLabelColor
        settingsButton.wantsLayer = true; settingsButton.layer?.cornerRadius = 12
        settingsButton.toolTip = "面板设置"; settingsButton.setAccessibilityLabel("面板设置")
        settingsButton.identifier = NSUserInterfaceItemIdentifier("GLMRole.header.settings")   // 稳定身份：header 原位重建后焦点可恢复
        settingsButton.widthAnchor.constraint(equalToConstant: 24).isActive = true
        settingsButton.heightAnchor.constraint(equalToConstant: 24).isActive = true
        header.addArrangedSubview(settingsButton)
        return header
    }

    // 底栏单行（2026-11-22）：版本胶囊 … spacer … 更新时间 + 刷新按钮；updateMessage 出现时
    // footer 自然增高（不做 hard 高度约束，面板高度按 fittingSize 计算）。退出仅存 ⚙ 菜单，
    // ⌘Q 由 GLMPanelRootView 兜底。
    private func makePanelFooter(_ s: GLMPanelSnapshot) -> NSView {
        let footer = GLMPanelStack(); footer.orientation = .vertical; footer.alignment = .leading; footer.spacing = 8
        footer.edgeInsets = NSEdgeInsets()   // NSStackView 默认 6pt insets 会让单行不贴 slot 边缘
        // 单行不用 NSStackView：gravityAreas 在固定行宽 + 弹性 spacer 下行尾不保证贴右
        // （实测按钮右缘距 slot 右缘 ~13pt，左右边缘间距不对称），改为普通视图手排约束
        let meta = NSView(); meta.translatesAutoresizingMaskIntoConstraints = false
        // 版本胶囊（左，pillNeutral 新视觉态：常驻 6% / hover 12%，不影响其他按钮的 0/8%），
        // 右上角 6px 更新圆点钉挂（越出边界 2pt；hitTest 由胶囊整体承接）
        let shortVersion = BuildInfo.version.split(separator: "-").first.map(String.init) ?? BuildInfo.version
        let version = GLMPanelAction(title: shortVersion, target: self, action: #selector(manualUpdate))
        version.isBordered = false; version.focusRingType = .default; version.wantsLayer = true
        version.layer?.cornerRadius = 12; version.pillNeutral = true
        version.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        version.attributedTitle = NSAttributedString(string: shortVersion, attributes: [
            .foregroundColor: NSColor.labelColor,
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)])
        version.toolTip = "\(BuildInfo.version) · 点击检查更新"
        version.alignment = .center
        version.identifier = NSUserInterfaceItemIdentifier("GLMRole.footer.version")
        version.heightAnchor.constraint(equalToConstant: 24).isActive = true
        version.widthAnchor.constraint(greaterThanOrEqualToConstant: ceil(version.attributedTitle.size().width) + 20).isActive = true
        let dot = GLMAccentDotView(); dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true; dot.layer?.cornerRadius = 3; dot.layer?.masksToBounds = true
        dot.isHidden = !s.updateButtonVisible
        version.addSubview(dot)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 6), dot.heightAnchor.constraint(equalToConstant: 6),
            dot.topAnchor.constraint(equalTo: version.topAnchor, constant: -2),
            dot.trailingAnchor.constraint(equalTo: version.trailingAnchor, constant: -2)])
        meta.addSubview(version)
        // 更新时间（右一）：成功 → 「HH:mm 更新」；主额度失败 → 红字「刷新失败」，tooltip 保留
        // 完整 errorLine（含「最后成功 …」原成功时间，时间口径绝不跳到失败时刻）；无数据 → 「—」
        let updatedAt: NSTextField
        if let errorLine = s.quota.week.errorLine {
            updatedAt = panelLabel("刷新失败", size: 11, color: .systemRed)
            updatedAt.toolTip = errorLine
        } else if !s.quotaLastOKText.isEmpty {
            updatedAt = panelLabel("\(s.quotaLastOKText) 更新", size: 11, color: .secondaryLabelColor)
        } else {
            updatedAt = panelLabel("—", size: 11, color: .secondaryLabelColor)
        }
        updatedAt.identifier = NSUserInterfaceItemIdentifier("GLMRole.footer.updatedAt")
        meta.addSubview(updatedAt)
        // 刷新按钮（右二，subtle accent 18% pill）：仅手动刷新在飞时「刷新中…」并禁点，
        // 自动 10s 轮询不置位；失败信号由更新时间红字承担，按钮文案不变
        let refresh = GLMPanelAction(title: "数据刷新", target: self, action: #selector(onRefresh))
        refresh.isBordered = false; refresh.focusRingType = .default; refresh.wantsLayer = true
        refresh.layer?.cornerRadius = 6; refresh.subtleBackground = true
        refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "数据刷新")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        refresh.imagePosition = .imageLeft
        // isBordered=false 的 NSButton 内容默认左对齐：显式居中 + icon 紧贴 title，
        // 否则内容偏左、icon 与文字之间留出系统默认大间距
        refresh.alignment = .center
        refresh.imageHugsTitle = true
        refresh.contentTintColor = GLMPeakTint.accent
        refresh.attributedTitle = NSAttributedString(string: s.refreshInFlight ? "刷新中…" : "数据刷新", attributes: [
            .foregroundColor: GLMPeakTint.accent,
            .font: NSFont.systemFont(ofSize: 12, weight: .medium)])
        refresh.isEnabled = !s.refreshInFlight
        refresh.keyEquivalent = "r"; refresh.keyEquivalentModifierMask = .command
        refresh.identifier = NSUserInterfaceItemIdentifier("GLMRole.footer.refresh")
        refresh.heightAnchor.constraint(equalToConstant: 28).isActive = true
        refresh.widthAnchor.constraint(greaterThanOrEqualToConstant: ceil(refresh.attributedTitle.size().width) + 11 + 4 + 20).isActive = true
        meta.addSubview(refresh)
        for v in [version, updatedAt, refresh] { v.translatesAutoresizingMaskIntoConstraints = false }
        footer.addArrangedSubview(meta)
        NSLayoutConstraint.activate([
            // 左：胶囊贴左缘；右：按钮贴右缘；更新时间贴按钮左侧 —— 与 slot 左右内缩对称
            version.leadingAnchor.constraint(equalTo: meta.leadingAnchor),
            version.centerYAnchor.constraint(equalTo: meta.centerYAnchor),
            refresh.trailingAnchor.constraint(equalTo: meta.trailingAnchor),
            refresh.centerYAnchor.constraint(equalTo: meta.centerYAnchor),
            updatedAt.trailingAnchor.constraint(equalTo: refresh.leadingAnchor, constant: -8),
            updatedAt.centerYAnchor.constraint(equalTo: meta.centerYAnchor),
            updatedAt.leadingAnchor.constraint(greaterThanOrEqualTo: version.trailingAnchor, constant: 8),
            meta.heightAnchor.constraint(equalToConstant: 28)])
        meta.widthAnchor.constraint(equalTo: footer.widthAnchor).isActive = true
        if let msg = s.updateMessage { footer.addArrangedSubview(panelLabel(msg, color: .secondaryLabelColor)) }
        return footer
    }

    // Optional geometry trace is confined to the isolated fake-data preview.
    private func tracePopover(_ reason: String) {
        guard previewPopover && CommandLine.arguments.contains("--preview-trace") else { return }
        for delay in [0.0, 0.05, 0.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, self.popover.isShown, let window = self.panelController.view.window else { return }
                let frame = window.frame
                print("GLM_POPOVER_TRACE \(reason) +\(delay) id=\(window.windowNumber) x=\(frame.minX) y=\(frame.minY) w=\(frame.width) h=\(frame.height)")
                fflush(stdout)
            }
        }
    }

    // Offline regression: uses the actual NSPopover and its AppKit controls, with fake data only.
    private func testPreviewPopover() {
        // 前一实例刚退出或环境 busy 时 popover 可能未及弹出：重试打开并等待（≤2s）
        if !popover.isShown { togglePanel() }
        var openWaited = 0.0
        while !popover.isShown && openWaited < 2.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            openWaited += 0.1
            if !popover.isShown { togglePanel() }
        }
        guard previewPopover, popover.isShown, let window = panelController.view.window else {
            fputs("GLM popover test: FAIL opening\n", stderr); exit(1)
        }
        let initial = window.frame
        let initialTop = initial.maxY
        var previousHeight = initial.height
        var clickOffset = NSPoint.zero
        let originalController = popover.contentViewController
        let originalDocument = panelScroll.documentView
        enum HeightChange { case increase, decrease, same }
        func buttons(_ view: NSView) -> [NSButton] {
            ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap { buttons($0) }
        }
        func fail(_ message: String) -> Never { fputs("GLM popover test: FAIL \(message)\n", stderr); exit(1) }
        // 环境扰动恢复标记：测试期间用户真实点击/激活切换可能把 popover 关掉（生产语义正确），
        // 此时重开并以当前高度为新基线继续；视图身份变化仍是硬失败
        var envRecovered = false
        func verify(_ step: String, _ change: HeightChange, strictAnchor: Bool = true) {
            guard popover.contentViewController === originalController, panelScroll.documentView === originalDocument else {
                fail("view identity changed at \(step)"); return
            }
            if !popover.isShown {
                togglePanel()
                guard popover.isShown else { fail("reopen at \(step)"); return }
                envRecovered = true
                print("GLM_POPOVER_TEST \(step): env-close recovered")
            }
            guard panelController.view.window === window else {
                fail("window identity changed at \(step)"); return
            }
            if envRecovered {
                previousHeight = window.frame.height
            } else {
                // async-refresh 的锚点免检：菜单栏邻居宽度变化会平移锚点（环境噪声），
                // 锚点稳定性已由前面每步与两侧边缘放置检查覆盖
                if strictAnchor, abs(window.frame.maxY - initialTop) >= 1 {
                    fail("popover anchor moved at \(step)"); return
                }
                let delta = window.frame.height - previousHeight
                let heightIsCorrect: Bool
                switch change {
                case .increase: heightIsCorrect = delta > 0.5
                case .decrease: heightIsCorrect = delta < -0.5
                case .same: heightIsCorrect = abs(delta) <= 0.5
                }
                guard heightIsCorrect else {
                    fail("unexpected height change \(delta) at \(step)"); return
                }
                previousHeight = window.frame.height
            }
            print("GLM_POPOVER_TEST \(step): \(NSStringFromRect(window.frame))")
            fflush(stdout)
        }
        func click(_ action: Selector, tag: Int? = nil) {
            guard let button = buttons(panelController.view).first(where: { $0.action == action && (tag == nil || $0.tag == tag!) }) else {
                fail("control missing \(action)"); return
            }
            _ = button.scrollToVisible(button.bounds)
            panelController.view.layoutSubtreeIfNeeded()
            clickOffset = panelScroll.contentView.bounds.origin
            let location = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                    fail("cannot create mouse event for \(action)"); return
                }
                NSApp.sendEvent(event)
            }
        }
        // 九张卡片增加了固定外框高度：连续展开多个模型窗会顶到最大高度，
        // 截断区内继续展开不会改变窗口高。逐项开/收可让每步都在非截断区验证真实增减；
        // 收起 Token 表后，再验证 MCP 与 footer（刷新提示行）的增减。
        let steps: [(HeightChange, () -> Void)] = [
            (.increase, { click(#selector(self.toggleModels(_:)), tag: 0) }),
            (.decrease, { click(#selector(self.toggleModels(_:)), tag: 0) }),
            (.increase, { click(#selector(self.toggleModels(_:)), tag: 1) }),
            (.decrease, { click(#selector(self.toggleModels(_:)), tag: 1) }),
            (.increase, { click(#selector(self.toggleModels(_:)), tag: 2) }),
            (.decrease, { click(#selector(self.toggleModels(_:)), tag: 2) }),
            (.decrease, { click(#selector(self.toggleToken)) }),
            (.decrease, { click(#selector(self.toggleMCP)) }),
            (.increase, { click(#selector(self.toggleMCP)) }),
            (.increase, { click(#selector(self.onRefresh)) })
        ]
        func run(_ index: Int) {
            if index == steps.count {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    verify("async-refresh", .same, strictAnchor: false)
                    // 多窗展开状态单独做重开保持回归；这里直接布置终态，避免在截断区追加无高度变化的点击。
                    self.expandedModelWindows = [0, 2]
                    self.rebuildPanel()
                    guard self.expandedModelWindows == [0, 2] else { fail("model expansion state lost"); return }
                    self.popover.performClose(nil)
                    guard !self.popover.isShown else { fail("close"); return }
                    self.togglePanel()
                    guard self.popover.isShown, self.expandedModelWindows == [0, 2] else { fail("reopen or state"); return }
                    guard let screen = self.statusItem.button?.window?.screen ?? NSScreen.main else { fail("missing screen"); return }
                    let visible = screen.visibleFrame
                    self.popover.performClose(nil)
                    for x in [visible.minX + 2, visible.maxX - 22] {
                        let host = NSWindow(contentRect: NSRect(x: x, y: visible.maxY - 20, width: 20, height: 18), styleMask: [.borderless], backing: .buffered, defer: false)
                        host.level = .statusBar; host.orderFront(nil)
                        guard let anchor = host.contentView else { fail("edge anchor"); return }
                        self.popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
                        guard self.popover.isShown, let frame = self.panelController.view.window?.frame,
                              frame.minX >= visible.minX - 1, frame.maxX <= visible.maxX + 1,
                              frame.minY >= visible.minY - 1, frame.maxY <= visible.maxY + 40 else { fail("screen-edge placement"); return }
                        print("GLM_POPOVER_TEST edge: \(NSStringFromRect(frame))")
                        self.popover.performClose(nil); host.orderOut(nil)
                    }
                    print("GLM popover test: PASS (live resize, stable anchor, scroll restoration, controls, async refresh, close/reopen, left/right edges)")
                    exit(0)
                }
                return
            }
            steps[index].1()
            // 0.25s：步进过紧时下一次点击可能落在上一步布局收敛前（偶发 0 高度差误报）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                verify("step-\(index)", steps[index].0)
                if envRecovered {
                    envRecovered = false   // 环境关闭后重开，滚动基线已失效，本步跳过滚动断言
                } else {
                    self.panelScroll.layoutSubtreeIfNeeded()
                    let clip = self.panelScroll.contentView
                    let documentHeight = self.panelScroll.documentView?.frame.height ?? clip.bounds.height
                    let maxY = max(0, documentHeight - clip.bounds.height)
                    let expectedY = min(maxY, max(0, clickOffset.y))
                    guard abs(clip.bounds.origin.y - expectedY) < 1 else {
                        fail("scroll offset changed at step-\(index)"); return
                    }
                }
                run(index + 1)
            }
        }
        run(0)
    }

    /// 悬停开合时序回归：几何与指针位置全部注入固定值，不依赖真实鼠标/屏幕。
    /// 真实 tracking 事件（鼠标划过图标/面板）仍可能扰动，测试须逐个运行、勿在菜单栏上移动鼠标。
    private func testHoverPresentation() {
        func fail(_ message: String) -> Never { fputs("GLM hover test: FAIL \(message)\n", stderr); exit(1) }
        guard let hover = panelHoverController, hover.isEnabled else {
            fail("hover controller missing or disabled")
        }
        // 断开真实 tracking：预览图标会真的出现在菜单栏，真实光标的 enter/exit 会取消合成时序
        hover.detachTrackingForTesting()
        let iconRect = NSRect(x: 1200, y: 1055, width: 40, height: 24)
        let panelRect = NSRect(x: 1180, y: 640, width: 340, height: 400)
        hover.statusItemFrame = { iconRect }
        hover.panelFrame = { panelRect }
        func wait(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        func expectShown(_ shown: Bool, _ step: String) {
            guard popover.isShown == shown else {
                fail("\(step): expected shown=\(shown), actual=\(popover.isShown), hoverMarked=\(panelPresentedByHover), controllerEnabled=\(hover.isEnabled)")
            }
            print("GLM_HOVER_TEST \(step): ok")
        }
        // 固定指针位置的便捷写法
        func pointAt(_ x: CGFloat, _ y: CGFloat) { hover.pointerLocation = { NSPoint(x: x, y: y) } }

        // 起始态：自动开面板（点击语义）先关掉，从关闭态起跑
        if popover.isShown { togglePanel() }
        wait(0.3)
        expectShown(false, "initial-close")

        // 1. 图标驻留 0.2s 才打开；0.1s 不开
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.1)
        guard !popover.isShown else { fail("dwell 0.1s must not open") }
        wait(0.5)
        expectShown(true, "dwell-opens")
        guard panelPresentedByHover else { fail("hover-open must mark presentedByHover") }

        // 2. 图标→面板跨桥区：先排 hide 后被面板 enter 取消，保持打开
        pointAt(panelRect.midX, panelRect.midY)
        hover.iconExited()
        wait(0.05)
        hover.panelEntered()
        wait(0.6)
        expectShown(true, "icon-to-panel-keeps-open")

        // 3. 离开面板（远离）→ 0.3s 收起
        pointAt(200, 300)
        hover.panelExited()
        wait(0.15)
        guard popover.isShown else { fail("0.15s after leave must still be open") }
        wait(0.45)
        expectShown(false, "leave-closes")
        guard !panelPresentedByHover else { fail("close must reset presentedByHover") }

        // 4. 重新悬停打开 → 首次点击=pin（不关闭）；pin 后离开图标不收
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.6)
        expectShown(true, "reopens-by-dwell")
        togglePanel()
        guard popover.isShown, !panelPresentedByHover else { fail("first click on hover-open panel must pin") }
        print("GLM_HOVER_TEST click-pins: ok")
        hover.iconExited()
        wait(0.6)
        expectShown(true, "pinned-survives-icon-exit")

        // 5. pin 后再点 → 关闭
        togglePanel()
        expectShown(false, "second-click-closes")

        // 6. 面板内点击=pin（local monitor 置位）→ 离开面板不收
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.6)
        guard popover.isShown, panelPresentedByHover else { fail("reopens-by-dwell again") }
        panelPresentedByHover = false   // 与 installClickMonitors 面板内点击处置一致
        hover.panelExited()
        wait(0.6)
        expectShown(true, "panel-click-pinned-survives-exit")
        togglePanel()
        expectShown(false, "close-after-panel-pin")

        // 7. ⚙ 设置菜单开关：运行时即时生效（preview 不落盘，断言只验证翻转本身）
        let menu = makePanelSettingsMenu()
        let hoverItem = menu.items.first { $0.title == "悬停自动展开" }
        guard let hoverItem else { fail("settings menu missing hover item") }
        guard menu.items.contains(where: { $0.title == "开机自启" }) else { fail("settings menu missing login item") }
        guard menu.items.contains(where: { $0.title == "退出 GlmUsage" }) else { fail("settings menu missing quit item") }
        guard menu.items.contains(where: { $0.title.hasPrefix("背景样式（") }) else { fail("settings menu missing background item") }
        guard menu.items.contains(where: { $0.title == "卡片显示与排序…" }) else { fail("settings menu missing card settings item") }
        let loginItem = menu.items.first { $0.title == "开机自启" }!
        guard loginItem.state == (isLoginItemEnabled() ? .on : .off) else { fail("login item state must reflect plist") }
        let expectedState: NSControl.StateValue = panelHoverEnabled ? .on : .off
        guard hoverItem.state == expectedState else { fail("menu item state mismatch") }
        let wasEnabled = panelHoverController?.isEnabled == true
        toggleHoverPanel()
        guard panelHoverController?.isEnabled == !wasEnabled else { fail("toggle must flip runtime state") }
        toggleHoverPanel()
        guard panelHoverController?.isEnabled == wasEnabled else { fail("second toggle must restore") }
        print("GLM_HOVER_TEST settings-toggle: ok")

        // 8. 关闭开关时仍处 hover 呈现的面板应收起（toggleHoverPanel 委托的控制器行为）；
        //    直接调控制器以隔离 preview 下「偏好值≠arg 启用态」的分叉
        hover.iconEntered()
        wait(0.6)
        guard popover.isShown, panelPresentedByHover else { fail("reopen for disable test") }
        hover.setEnabled(false)
        wait(0.2)
        expectShown(false, "disable-while-hover-open-closes")
        hover.setEnabled(true)

        print("GLM hover test: PASS")
        exit(0)
    }

    // Test-only AppKit event dispatch. The isolated preview never loads real credentials or history.
    private func testHistoryInteraction() {
        let resultFile = "/tmp/glm_quota_history_test_result.txt"
        func fail(_ message: String) -> Never {
            fputs("GLM history test: FAIL \(message)\n", stderr)
            try? "FAIL \(message)".write(toFile: resultFile, atomically: true, encoding: .utf8)
            exit(1)
        }
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        if panelController.view.window?.isKeyWindow != true {
            popover.performClose(nil); RunLoop.current.run(until: Date().addingTimeInterval(0.3)); togglePanel()
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        guard let window = panelController.view.window, window.isKeyWindow, let initial = historyCanvasForFocus,
              let snapshot = historySnapshot else { fail("key window or fixture unavailable; keyboard unverified") }
        let records = snapshot.state.closed + (snapshot.state.current.map { [$0] } ?? [])
        guard records.count >= 13 else { fail("13-cycle fixture unavailable") }
        func hasSeparateUsageRow(_ view: NSView) -> Bool {
            if let label = view as? NSTextField,
               label.stringValue.hasPrefix("已用 "), label.stringValue.contains("%") { return true }
            return view.subviews.contains(where: hasSeparateUsageRow)
        }
        // The legend names the two portions of a single track; only a numeric
        // percentage row duplicates the values already shown beneath each date.
        guard !hasSeparateUsageRow(NSTextField(labelWithString: "已用 / 距上限")),
              hasSeparateUsageRow(NSTextField(labelWithString: "已用 68% · 最后观测剩余 3,200 / 10,000 积分")) else {
            fail("usage-row classification must distinguish legend from duplicate values")
        }
        guard !hasSeparateUsageRow(panelController.view) else { fail("percentage must be under each date, not in a separate detail row") }
        initial.scrollToVisible(initial.bounds); panelController.view.layoutSubtreeIfNeeded(); window.acceptsMouseMovedEvents = true
        func mouse(_ type: NSEvent.EventType, _ view: NSView, _ point: NSPoint) {
            guard let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: type == .leftMouseDown ? 1 : 0, pressure: 1) else { fail("mouse event") }
            NSApp.sendEvent(event)
        }
        func key(_ code: UInt16, _ text: String = "") {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { fail("key event") }
            NSApp.sendEvent(event)
        }
        var reached = window.firstResponder === initial
        for _ in 0..<30 where !reached { key(48, "\t"); reached = window.firstResponder === initial }
        guard reached else { fail("history canvas not reachable with Tab") }
        let columns = GLMQuotaHistoryGeometry.columns(width: initial.bounds.width, height: initial.bounds.height, count: initial.records.count)
        guard columns.count == 6 else { fail("six columns not laid out") }
        let point = NSPoint(x: columns[0].maxX - 0.5, y: initial.bounds.midY)
        mouse(.mouseMoved, initial, point)
        guard initial.hover == initial.records[0].id else { fail("hover column edge") }
        mouse(.leftMouseDown, initial, point); mouse(.leftMouseUp, initial, point)
        guard historyBrowser.selectedCycleID == initial.records[0].id else { fail("click selection") }
        mouse(.mouseMoved, initial, NSPoint(x: columns[1].midX, y: initial.bounds.midY))
        guard initial.hover == initial.records[1].id else { fail("hover changes temporary selection") }
        key(123)
        guard historyBrowser.selectedCycleID == records[6].id,
              let afterPage = historyCanvasForFocus, afterPage !== initial,
              window.firstResponder === afterPage else { fail("cross-page left/focus") }
        key(124)
        guard historyBrowser.selectedCycleID == records[7].id else { fail("cross-page right") }
        key(124)
        guard historyBrowser.selectedCycleID == records[8].id else { fail("repeated keyboard focus") }
        let selectionBeforeRefresh = historyBrowser.selectedCycleID
        rebuildPanel(force: true)   // 焦点恢复断言依赖真实重建：无变化跳过会让该检查空转
        guard let refreshedCanvas = historyCanvasForFocus,
              window.firstResponder === refreshedCanvas,
              historyBrowser.selectedCycleID == selectionBeforeRefresh else { fail("refresh lost history keyboard focus or selection") }
        guard (refreshedCanvas.accessibilityValue() as? String)?.contains("窗口变化待确认") != true else { fail("current pending notice leaked into closed cycle details") }
        func findButton(_ view: NSView, title: String? = nil, action: Selector? = nil) -> NSButton? {
            if let button = view as? NSButton, (title == nil || button.title == title), (action == nil || button.action == action) { return button }
            for child in view.subviews { if let found = findButton(child, title: title, action: action) { return found } }
            return nil
        }
        func clickButton(_ button: NSButton) {
            button.scrollToVisible(button.bounds); panelController.view.layoutSubtreeIfNeeded()
            let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
            mouse(.leftMouseDown, button, center); mouse(.leftMouseUp, button, center)
        }
        guard let newer = findButton(panelController.view, title: "›"), !newer.isEnabled,
              newer.accessibilityLabel() == "更新的周期" else { fail("latest page boundary or accessible navigation label") }
        guard let older = findButton(panelController.view, title: "‹") else { fail("older button missing") }
        clickButton(older)
        guard historyBrowser.pageAnchorID != nil else { fail("older page click") }
        guard let more = findButton(panelController.view, title: "更早") else { fail("earlier button missing") }
        clickButton(more)
        guard historyBrowser.loadedLimit >= 24, historyBrowser.visibleRange(records).lowerBound == 0 else { fail("earlier page click") }
        let selectedBeforeCollapse = historyBrowser.selectedCycleID
        guard let fold = findButton(panelController.view, action: #selector(toggleHistory)) else { fail("fold button missing") }
        clickButton(fold)
        guard !historyExpanded else { fail("collapse") }
        guard let unfold = findButton(panelController.view, action: #selector(toggleHistory)) else { fail("unfold button missing") }
        clickButton(unfold)
        guard historyExpanded && historyBrowser.selectedCycleID == selectedBeforeCollapse else { fail("reopen preserves selection") }
        print("GLM history test: PASS (tab, hover, click, paging, earlier, fold, cross-page and repeated keyboard)")
        try? "PASS".write(toFile: resultFile, atomically: true, encoding: .utf8)
        exit(0)
    }

    // 外观观察回归：不动系统设置，程序化翻转 App/按钮外观覆盖（两者一起翻，任一 KVO 先到都收敛），
    // 断言 KVO 触发同一套重画路径（reconcileBarAppearance / renderBarIfThemeChanged），
    // 深浅两个方向 barThemeDark 快照都要翻转。不依赖 key window（纯菜单栏图渲染）。
    // ⚠️ 检查必须用 asyncAfter 链而非嵌套 RunLoop 等待：KVO 处理走 main.async，而主队列
    // 在当前 main-queue 块（本测试自身）排空中不会重入，嵌套 RunLoop 永远等不到它们。
    private func testAppearanceObservation() {
        let resultFile = "/tmp/glm_appearance_test_result.txt"
        func fail(_ message: String) -> Never {
            fputs("GLM appearance test: FAIL \(message)\n", stderr)
            try? "FAIL \(message)".write(toFile: resultFile, atomically: true, encoding: .utf8)
            exit(1)
        }
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        renderBar()   // 建立基线：barThemeDark 快照与菜单栏图
        guard let baseline = barThemeDark, let button = statusItem.button else { fail("baseline render unavailable") }
        let target = NSAppearance(named: baseline ? NSAppearance.Name.aqua : NSAppearance.Name.darkAqua)
        let passMessage = "GLM appearance test: PASS (effectiveAppearance KVO drives menubar rerender in both directions)"
        var phase = 0          // 0 = 等待翻转到相反主题；1 = 等待翻回基线主题
        var attempts = 0       // 每 0.1s 检查一次，60 次（6s）超时
        func check() {
            attempts += 1
            guard attempts <= 60 else { fail(phase == 0
                ? "appearance flip did not trigger the menubar rerender via KVO"
                : "appearance flip back did not trigger the menubar rerender via KVO") }
            if phase == 0 {
                if barThemeDark != nil && barThemeDark != baseline {
                    phase = 1; attempts = 0
                    // 方向二：恢复系统跟随（两个方向都必须再次触发）
                    NSApp.appearance = nil
                    button.appearance = nil
                }
            } else if barThemeDark == baseline {
                print(passMessage)
                try? "PASS".write(toFile: resultFile, atomically: true, encoding: .utf8)
                exit(0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { check() }
        }
        NSApp.appearance = target
        button.appearance = target
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { check() }
    }

    private func testConnectionPresentation() {
        func fail(_ message: String) -> Never { fputs("GLM connection test: FAIL \(message)\n", stderr); exit(1) }
        func buttons(_ view: NSView) -> [NSButton] {
            ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap { buttons($0) }
        }
        func fields(_ view: NSView) -> [NSSecureTextField] {
            ((view as? NSSecureTextField).map { [$0] } ?? []) + view.subviews.flatMap { fields($0) }
        }
        // Deterministic native-control activation, not a claim of hardware mouse coverage.
        // Cua separately verifies the visible title/settings path in a real AppKit window.
        func click(_ button: NSButton) {
            guard let window = button.window else { fail("button window missing") }
            button.scrollToVisible(button.bounds); window.contentView?.layoutSubtreeIfNeeded()
            button.performClick(nil)
        }
        func titleButton() -> NSButton {
            guard let title = buttons(panelHeaderSlot).first(where: { $0.identifier?.rawValue == "GLMConnectionTitle" }),
                  title.title == "GLM 用量", title.action == #selector(onConnectPlan),
                  title.toolTip?.contains("连接设置") == true, title.canBecomeKeyView else { fail("hidden title entry missing or inaccessible") }
            return title
        }
        func expectSettingsDialog(_ trigger: () -> Void, verifyEditShortcuts: Bool = false) {
            var inspected = false
            // A run-loop timer, not a main-queue block: NSAlert's nested modal loop
            // cannot re-enter the GCD block that started this fixture.
            let inspection = Timer(timeInterval: 0.1, repeats: true) { timer in
                guard let modal = NSApp.modalWindow else { return }
                let secureFields = fields(modal.contentView ?? NSView())
                guard let content = modal.contentView,
                      buttons(content).contains(where: { $0.title == "取消" }),
                      secureFields.count == 1,
                      let secureField = secureFields.first else { fail("settings dialog or secure field missing") }
                func containsTitle(_ view: NSView) -> Bool {
                    ((view as? NSTextField)?.stringValue == "连接设置") || view.subviews.contains(where: containsTitle)
                }
                guard containsTitle(content) else { fail("settings dialog title is misleading") }
                if verifyEditShortcuts {
                    // 校验标准 Edit 主菜单与模态弹窗内真实快捷键派发（⌘V 目标路由 + ⌘A 真实 sendEvent，不触碰系统剪贴板）
                    guard let editMenu = NSApp.mainMenu?.items.dropFirst().first?.submenu else {
                        fail("mainMenu Edit submenu missing")
                    }
                    let expected: [(Selector, String, NSEvent.ModifierFlags)] = [
                        (Selector(("undo:")), "z", .command),
                        (Selector(("redo:")), "z", [.command, .shift]),
                        (#selector(NSText.cut(_:)), "x", .command),
                        (#selector(NSText.copy(_:)), "c", .command),
                        (#selector(NSText.paste(_:)), "v", .command),
                        (#selector(NSText.selectAll(_:)), "a", .command),
                    ]
                    for (action, key, mask) in expected {
                        guard let item = editMenu.items.first(where: { $0.action == action }),
                              item.keyEquivalent == key,
                              item.keyEquivalentModifierMask == mask else {
                            fail("mainMenu Edit item missing or misconfigured: \(action)")
                        }
                    }
                    guard modal.isKeyWindow else { fail("settings dialog did not become key window for keyboard shortcut check") }
                    guard let editor = secureField.currentEditor(),
                          modal.firstResponder === editor else {
                        fail("secure field is not initial first responder with active editor")
                    }
                    secureField.stringValue = "glm-test-key"
                    editor.selectedRange = NSRange(location: 0, length: 0)
                    guard let pasteItem = editMenu.items.first(where: { $0.action == #selector(NSText.paste(_:)) }),
                          let pasteTarget = NSApp.target(forAction: #selector(NSText.paste(_:)), to: nil, from: pasteItem) as AnyObject?,
                          pasteTarget === editor else {
                        fail("paste action does not resolve to secure field editor in modal dialog")
                    }
                    guard let cmdA = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: .command,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: modal.windowNumber,
                        context: nil, characters: "a", charactersIgnoringModifiers: "a",
                        isARepeat: false, keyCode: 0
                    ) else { fail("failed to synthesize Cmd+A event") }
                    NSApp.sendEvent(cmdA)
                    guard editor.selectedRange == NSRange(location: 0, length: "glm-test-key".count) else {
                        fail("Cmd+A via NSApp.sendEvent did not select secure field text (range=\(editor.selectedRange))")
                    }
                    secureField.stringValue = ""
                }
                inspected = true; timer.invalidate()
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                modal.orderOut(nil)
            }
            RunLoop.current.add(inspection, forMode: .common)
            RunLoop.current.add(inspection, forMode: .modalPanel)
            defer { inspection.invalidate() }
            trigger()
            let deadline = Date().addingTimeInterval(2)
            while !inspected && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
            guard inspected else { fail("entry did not open native settings dialog") }
        }
        guard buttons(panelFooterSlot).allSatisfy({ $0.action != #selector(onConnectPlan) }),
              !buttons(panelRoot).contains(where: { $0.title == "修复连接" }) else { fail("normal state exposes connection controls") }
        expectSettingsDialog({ click(titleButton()) }, verifyEditShortcuts: true)
        for error in [CredStore.keychainUnavailableMessage, CredStore.v2LockedMessage] {
            usage.quotaError = error; usage.resetCardsError = nil; rebuildPanel()
            guard let repair = buttons(panelRoot).first(where: { $0.title == "修复连接" }) else { fail("locked state has no repair entry") }
            click(repair)
            guard updateMessage?.contains("预览模式：解锁") == true else { fail("repair did not choose unlock route") }
        }
        usage.quotaError = nil; usage.resetCardsError = CredStore.v2LockedMessage; rebuildPanel()
        guard buttons(panelRoot).contains(where: { $0.title == "修复连接" }) else { fail("reset credential lock has no repair entry") }
        usage.resetCardsError = nil
        for error in [CredStore.missingPlanMessage, CredStore.newCredentialMessage, "HTTP 401", "HTTP 403"] {
            usage.quotaError = error; rebuildPanel()
            guard buttons(panelRoot).contains(where: { $0.title == "修复连接" }) else { fail("credential failure has no repair entry") }
        }
        guard let repair = buttons(panelRoot).first(where: { $0.title == "修复连接" }) else { fail("repair entry missing") }
        expectSettingsDialog { click(repair) }
        usage.quotaError = "HTTP 500"; rebuildPanel()
        guard !buttons(panelRoot).contains(where: { $0.title == "修复连接" }) else { fail("server failure should keep automatic retries, not request a Key") }
        usage.quotaError = nil; rebuildPanel()
        guard buttons(panelFooterSlot).allSatisfy({ $0.action != #selector(onConnectPlan) }) else { fail("footer setting button returned") }
        _ = titleButton()
        print("GLM connection test: PASS (native control activation, title entry, dialog/cancel, edit shortcuts, footer removal, unlock/manual repair, automatic retry state)")
        exit(0)
    }

    // 离线回归：每日用量交互（合成数据）。鼠标事件经 NSApp.sendEvent 真实派发
    // （悬停命中整天宽列、缺失/零日可读、离开保留选中、点击选日、键盘切换），非直接调内部方法。
    private func testCardSettings() {
        func fail(_ message: String) -> Never {
            fputs("GLM card settings test: FAIL \(message)\n", stderr)
            exit(1)
        }
        func allViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(allViews) }
        func cardOrder() -> [String] {
            panelRoot.arrangedSubviews.compactMap { view in
                guard view is GLMPanelCard, let raw = view.identifier?.rawValue,
                      raw.hasPrefix("GLMPanelCard.") else { return nil }
                return raw.replacingOccurrences(of: "GLMPanelCard.", with: "")
            }
        }
        // 前一实例刚退出时 popover 偶发未及弹出：与每日交互测试一致先补齐打开再断言
        if !popover.isShown { togglePanel() }
        var waited = 0.0
        while !popover.isShown && waited < 2.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            waited += 0.1
            if !popover.isShown { togglePanel() }
        }
        let expectedDefault = GLMPanelCardID.allCases.map(\.rawValue)
        guard cardOrder() == expectedDefault else { fail("default card order \(cardOrder())") }
        // ===== 模型速度/缓存命中两卡：fixture 注入快照断言（合成数据，绝不读真实库）=====
        func allTexts(_ root: NSView) -> [String] { allViews(root).compactMap { ($0 as? NSTextField)?.stringValue } }
        // 2026-11-15 拆列后每列是独立 NSTextField：断言按明细行聚合（行 = 模型名 + 统计列A + 统计列B）
        func cardView(_ id: String) -> NSView? {
            allViews(panelController.view).first { $0.identifier?.rawValue == "GLMPanelCard.\(id)" }
        }
        func statRowTexts(_ root: NSView?, _ name: String) -> [String]? {
            guard let root = root else { return nil }
            for view in allViews(root) {
                guard let stack = view as? NSStackView, stack.orientation == .horizontal else { continue }
                let texts = stack.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }
                if texts.first == name, texts.count == 3 { return texts }
            }
            return nil
        }
        guard statRowTexts(cardView("speed"), "glm-5.3-flashx") == ["glm-5.3-flashx", "153 tok/s", "首字2.3s"] else { fail("speed card fixture row missing") }
        guard statRowTexts(cardView("speed"), "k3.1-pro") == ["k3.1-pro", "40 tok/s", "首字8.7s"] else { fail("speed card fixture row missing") }
        guard statRowTexts(cardView("cache"), "GLM-5.3-Flash") == ["GLM-5.3-Flash", "96% 命中", "输入328M"] else { fail("cache card fixture row missing") }
        guard statRowTexts(cardView("cache"), "deepseek-flash") == ["deepseek-flash", "— 命中", "输入284K"] else { fail("cache-free model dash row missing") }
        guard statRowTexts(cardView("cache"), "整体") == ["整体", "95% 命中", "输入541M"] else { fail("cache overall row missing") }
        // 周期选择器：速度卡切「今天」立即换数据，缓存卡周期不受影响（相互独立）；随后切回近 7 天
        func periodButton(_ identifier: String) -> NSButton? {
            allViews(panelController.view).first(where: { ($0 as? NSButton)?.identifier?.rawValue == identifier }) as? NSButton
        }
        guard let speedToday = periodButton("SpeedPeriod.0") else { fail("speed period buttons missing") }
        speedToday.performClick(nil)
        guard speedStatsPeriod == .today else { fail("speed period did not switch") }
        guard statRowTexts(cardView("speed"), "GLM-5.3-Flash") == ["GLM-5.3-Flash", "61 tok/s", "首字3.6s"] else { fail("speed card today period switch") }
        // 独立性：速度卡已切「今天」，缓存卡仍显示近 7 天行
        guard statRowTexts(cardView("cache"), "GLM-5.3-Flash") == ["GLM-5.3-Flash", "96% 命中", "输入328M"] else { fail("cache period changed with speed card") }
        guard let speedSeven = periodButton("SpeedPeriod.1") else { fail("speed period buttons missing") }
        speedSeven.performClick(nil)
        guard speedStatsPeriod == .sevenDays else { fail("speed period did not switch back") }
        // 收起/展开：chevron 独立按钮真实点击，明细行随之消失/恢复；周期选择器保留在标题行，
        // 另一张卡不受影响（收起状态与周期选择一样相互独立）
        func collapseButton(_ identifier: String) -> NSButton? {
            allViews(panelController.view).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == identifier }
        }
        guard let speedCollapse = collapseButton("SpeedCollapse") else { fail("speed collapse button missing") }
        speedCollapse.performClick(nil)
        guard speedExpanded == false else { fail("speed card did not collapse") }
        guard statRowTexts(cardView("speed"), "glm-5.3-flashx") == nil else { fail("speed rows visible after collapse") }
        guard periodButton("SpeedPeriod.0") != nil else { fail("period selector lost after collapse") }
        guard statRowTexts(cardView("cache"), "GLM-5.3-Flash") == ["GLM-5.3-Flash", "96% 命中", "输入328M"] else { fail("cache card affected by speed collapse") }
        speedCollapse.performClick(nil)
        guard speedExpanded && statRowTexts(cardView("speed"), "glm-5.3-flashx") == ["glm-5.3-flashx", "153 tok/s", "首字2.3s"] else { fail("speed card did not re-expand") }
        guard let cacheCollapse = collapseButton("CacheCollapse") else { fail("cache collapse button missing") }
        cacheCollapse.performClick(nil)
        guard cacheExpanded == false else { fail("cache card did not collapse") }
        guard statRowTexts(cardView("cache"), "GLM-5.3-Flash") == nil else { fail("cache rows visible after collapse") }
        guard statRowTexts(cardView("speed"), "glm-5.3-flashx") == ["glm-5.3-flashx", "153 tok/s", "首字2.3s"] else { fail("speed card affected by cache collapse") }
        cacheCollapse.performClick(nil)
        guard cacheExpanded && statRowTexts(cardView("cache"), "GLM-5.3-Flash") == ["GLM-5.3-Flash", "96% 命中", "输入328M"] else { fail("cache card did not re-expand") }
        // 拆列对齐断言：同卡内两行统计列右缘 X 坐标一致（列A、列B 各自成列；坐标统一转换到
        // popover 内容视图比较）。两卡都处于展开 + 近 7 天状态，等布局稳定后测量。
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        panelScroll.layoutSubtreeIfNeeded()
        func statCellRightX(_ cardID: String, _ text: String) -> CGFloat? {
            guard let card = cardView(cardID),
                  let cell = allViews(card).compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == text }) else { return nil }
            return cell.convert(cell.bounds, to: panelController.view).maxX
        }
        for (cardID, rowA1, rowB1, rowA2, rowB2) in [("speed", "153 tok/s", "首字2.3s", "40 tok/s", "首字8.7s"),
                                                     ("cache", "96% 命中", "输入328M", "98% 命中", "输入84M")] {
            guard let a1 = statCellRightX(cardID, rowA1), let a2 = statCellRightX(cardID, rowA2), abs(a1 - a2) < 0.5 else { fail("\(cardID) column A right edges not aligned") }
            guard let b1 = statCellRightX(cardID, rowB1), let b2 = statCellRightX(cardID, rowB2), abs(b1 - b2) < 0.5 else { fail("\(cardID) column B right edges not aligned") }
        }
        // 生产布局偏好基线：preview 全程不得写入，结束前逐字节比对（不假定用户原先没有该配置）
        let productionLayoutData = UserDefaults.standard.data(forKey: GLMPanelLayout.defaultsKey)
        // 隐藏 + 排序后按可见顺序组装：resetCards 不动，daily 上移到 usage 之前，mcp 隐藏
        panelLayout.setVisible(false, for: .mcp)
        panelLayout.move(.daily, direction: .up)
        rebuildPanel()
        guard cardOrder() == ["quota", "peak", "resetCards", "daily", "usage", "cycle", "history", "speed", "cache"] else { fail("custom visible order \(cardOrder())") }
        // 隐藏 MCP 不得连带隐藏历史；全部隐藏（含历史）必须只留可恢复空态。
        for id in GLMPanelCardID.allCases { panelLayout.setVisible(false, for: id) }
        rebuildPanel()
        guard cardOrder().isEmpty else { fail("all-hidden left cards \(cardOrder())") }
        guard allViews(panelController.view).contains(where: { $0.identifier?.rawValue == "GLMPanelEmptyState" }) else { fail("all-hidden empty state") }
        guard allTexts(panelController.view).contains("卡片已全部隐藏，可通过右上角 ⚙ 设置菜单恢复。") else { fail("empty state copy") }
        restoreDefaultPanelLayout()
        guard cardOrder() == expectedDefault else { fail("restore default \(cardOrder())") }
        // ===== 动态 key view 链：重排后按可见顺序连接，而非旧固定 usage → chart → mcp =====
        func actionToggle(_ keyword: String) -> NSButton? {
            allViews(panelController.view).first { view in
                guard let b = view as? NSButton, let a11y = b.accessibilityLabel() else { return false }
                return a11y.contains(keyword)
            } as? NSButton
        }
        func chartCanvas() -> GLMDailyChartCanvas? {
            allViews(panelController.view).compactMap { $0 as? GLMDailyChartCanvas }.first
        }
        // 每日图移到用量情况之前，MCP 换到首位：链必须按可见顺序 mcp → daily(toggle, chart) → usage
        panelLayout.move(.daily, direction: .up)
        panelLayout.move(.mcp, to: 0)
        rebuildPanel()
        guard cardOrder() == ["mcp", "quota", "peak", "resetCards", "daily", "usage", "cycle", "history", "speed", "cache"] else { fail("key chain setup order \(cardOrder())") }
        guard let mcpToggle = actionToggle("MCP 工具") else { fail("key chain views missing: mcp") }
        guard let dailyToggle = actionToggle("每日用量") else { fail("key chain views missing: daily") }
        guard let usageToggle = actionToggle("用量情况") else { fail("key chain views missing: usage") }
        guard let canvas = chartCanvas() else { fail("key chain views missing: canvas") }
        guard mcpToggle.nextKeyView === dailyToggle else { fail("key chain mcp → daily toggle") }
        guard dailyToggle.nextKeyView === canvas else { fail("key chain daily toggle → chart") }
        guard canvas.nextKeyView === usageToggle else { fail("key chain chart → usage") }
        // 隐藏 daily 后链中不得留 chartCanvas：daily 卡片不在层级，链跳过它直连 usage
        panelLayout.setVisible(false, for: .daily)
        rebuildPanel()
        guard chartCanvas() == nil else { fail("hidden daily canvas still in hierarchy") }
        guard let mcpToggle2 = actionToggle("MCP 工具"), let usageToggle2 = actionToggle("用量情况"),
              let historyToggle2 = actionToggle("额度周期回顾") else { fail("hidden daily chain views") }
        guard mcpToggle2.nextKeyView === usageToggle2 else { fail("hidden daily left chart link") }
        // cycle 卡默认展开：usage → cycle 折叠头 → cycle 柱图 → 周期回顾标题（折叠头自 v1.6.0 起入链）
        if let cycleCanvas2 = allViews(panelController.view).compactMap({ $0 as? GLMCycleBudgetCanvas }).first,
           let cycleToggle2 = allViews(panelController.view).first(where: { $0.identifier?.rawValue == "GLMRole.cycle.toggle" }) as? NSButton {
            guard usageToggle2.nextKeyView === cycleToggle2,
                  cycleToggle2.nextKeyView === cycleCanvas2,
                  cycleCanvas2.nextKeyView === historyToggle2 else { fail("hidden daily broke usage → cycle → history") }
        } else {
            guard usageToggle2.nextKeyView === historyToggle2 else { fail("hidden daily broke usage → history") }
        }
        // 折叠 daily（真实点击 toggle）：toggle 保留在链中，chartCanvas 不在层级也不被链接
        panelLayout.setVisible(true, for: .daily)
        rebuildPanel()
        guard let dailyToggle3 = actionToggle("每日用量") else { fail("daily toggle missing before collapse") }
        dailyToggle3.performClick(nil)
        guard dailyExpanded == false else { fail("daily did not collapse via toggle") }
        guard chartCanvas() == nil else { fail("collapsed daily canvas still in hierarchy") }
        guard let mcpToggle3 = actionToggle("MCP 工具"), let collapsedDailyToggle = actionToggle("每日用量"),
              let usageToggle3 = actionToggle("用量情况") else { fail("collapsed chain views") }
        guard mcpToggle3.nextKeyView === collapsedDailyToggle else { fail("collapsed chain mcp → daily") }
        guard collapsedDailyToggle.nextKeyView === usageToggle3 else { fail("collapsed chain daily → usage") }
        // 恢复展开与默认布局，后续用例基于干净状态
        actionToggle("每日用量")?.performClick(nil)
        guard dailyExpanded else { fail("daily did not re-expand") }
        restoreDefaultPanelLayout()
        guard cardOrder() == expectedDefault else { fail("restore default \(cardOrder())") }
        // ===== 滚动钳制：内容溢出时滚到底；纯排序（高度不变）不改 offset；隐藏大卡片后钳制到新 maxY =====
        // 与 --preview-long 同款 30 模型假数据，保证内容必然超过 Popover 最大高度（截断区）
        let tallStats = ModelUsage(totalTokens: 9_000_000, totalCalls: 500, byModel: (1...30).map { ("glm-very-long-model-name-\($0)", Double($0 * 10_000)) })
        usage.tokensToday = tallStats; usage.tokens7d = tallStats; usage.tokens30d = tallStats
        expandedModelWindows = [0, 1, 2]
        rebuildPanel()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        panelScroll.layoutSubtreeIfNeeded()
        let clip = panelScroll.contentView
        func currentMaxY() -> CGFloat {
            max(0, (panelScroll.documentView?.frame.height ?? 0) - clip.bounds.height)
        }
        let fullMaxY = currentMaxY()
        guard fullMaxY > 1 else { fail("preview content did not overflow; cannot verify scroll clamping") }
        clip.scroll(to: NSPoint(x: 0, y: fullMaxY))
        let offsetBeforeSort = clip.bounds.origin.y
        panelLayout.move(.usage, direction: .up)
        rebuildPanel()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        panelScroll.layoutSubtreeIfNeeded()
        guard abs(clip.bounds.origin.y - offsetBeforeSort) < 1 else { fail("pure reorder changed scroll offset \(clip.bounds.origin.y) vs \(offsetBeforeSort)") }
        panelLayout.setVisible(false, for: .daily)
        panelLayout.setVisible(false, for: .mcp)
        rebuildPanel()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        panelScroll.layoutSubtreeIfNeeded()
        let shrunkMaxY = currentMaxY()
        guard shrunkMaxY < fullMaxY else { fail("hiding cards did not shrink content") }
        guard clip.bounds.origin.y >= -0.5 && clip.bounds.origin.y <= shrunkMaxY + 0.5 else { fail("scroll offset out of bounds after hide") }
        // 设置页进出：内容高度变化后 offset 仍钳制在界内，不留异常锚点漂移
        showCardSettings()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        panelScroll.layoutSubtreeIfNeeded()
        guard clip.bounds.origin.y >= -0.5 && clip.bounds.origin.y <= currentMaxY() + 0.5 else { fail("scroll offset out of bounds in settings") }
        finishCardSettings()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        panelScroll.layoutSubtreeIfNeeded()
        guard clip.bounds.origin.y >= -0.5 && clip.bounds.origin.y <= shrunkMaxY + 0.5 else { fail("scroll offset out of bounds after settings") }
        expandedModelWindows = []
        restoreDefaultPanelLayout()
        guard cardOrder() == expectedDefault else { fail("restore default \(cardOrder())") }
        // 统一 ⚙ 菜单：分组标题 + 卡片设置 + 背景样式子菜单 + 通用开关 + 退出，背景选择仍即时生效
        let panelMenu = makePanelSettingsMenu()
        let menuTitles = panelMenu.items.map(\.title)
        guard menuTitles == ["外观与布局", "卡片显示与排序…", "背景样式（\(backgroundStyle.title)）", "", "通用设置", "悬停自动展开", "开机自启", "", "退出 GlmUsage"] else { fail("panel menu structure \(menuTitles)") }
        guard let backgroundMenu = panelMenu.items[2].submenu else { fail("background submenu") }
        guard backgroundMenu.items.map(\.title).contains("纯色") else { fail("solid background missing") }
        for style in GLMPanelBackgroundStyle.allCases where style != .liquidGlass || Self.supportsLiquidGlass {
            guard let item = backgroundMenu.items.first(where: { $0.representedObject as? String == style.rawValue }) else { fail("background item \(style.rawValue)") }
            selectBackgroundStyle(item)
            guard backgroundStyle == style else { fail("background selection \(style.rawValue)") }
        }
        guard panelMenu.items[1].isEnabled else { fail("settings entry disabled outside settings") }
        guard !panelMenu.items[0].isEnabled, !panelMenu.items[4].isEnabled else { fail("group headers must be disabled") }
        guard panelMenu.items[8].action == #selector(onQuit), panelMenu.items[8].keyEquivalent == "q" else { fail("menu quit wiring") }
        // 底栏单行化：版本胶囊 / 更新时间 / 刷新按钮标识齐备，退出按钮移除（退出仅存 ⚙ 菜单）
        func allFooterButtons() -> [NSButton] { allViews(panelFooterSlot).compactMap { $0 as? NSButton } }
        guard let versionPill = allFooterButtons().first(where: { $0.identifier?.rawValue == "GLMRole.footer.version" }),
              versionPill.action == #selector(manualUpdate),
              versionPill.toolTip?.contains("点击检查更新") == true else { fail("footer version pill missing") }
        guard allViews(panelFooterSlot).contains(where: { $0.identifier?.rawValue == "GLMRole.footer.updatedAt" }) else { fail("footer updatedAt missing") }
        guard let refreshButton = allFooterButtons().first(where: { $0.identifier?.rawValue == "GLMRole.footer.refresh" }),
              refreshButton.action == #selector(onRefresh), refreshButton.isEnabled,
              refreshButton.keyEquivalent == "r", refreshButton.keyEquivalentModifierMask == .command,
              refreshButton.attributedTitle.string == "数据刷新" else { fail("footer refresh missing") }
        guard !allFooterButtons().contains(where: { $0.identifier?.rawValue == "GLMRole.footer.quit" }) else { fail("footer quit must be removed") }

        // ===== 原位设置页：显隐开关 + 上/下排序按钮 + 完成（全部走真实按钮事件） =====
        showCardSettings()
        guard showingCardSettings else { fail("settings did not open") }
        func editorView() -> GLMCardSettingsView? {
            allViews(panelController.view).compactMap { $0 as? GLMCardSettingsView }.first
        }
        func buttonWithID(_ identifier: String) -> NSButton? {
            allViews(panelController.view).first(where: { $0.identifier?.rawValue == identifier }) as? NSButton
        }
        guard let editor = editorView() else { fail("settings view missing") }
        // 键盘可达性回归：打开设置页后焦点必须落在设置视图上，Space 等按键不会落到残留的 ⚙ 设置按钮
        // 再把菜单弹出来关掉 transient Popover（Cua 真实按键验收发现的缺陷）。
        if let responder = panelController.view.window?.firstResponder {
            guard responder === editor.table else { fail("settings editor not initial first responder: \(responder)") }
        } else { fail("settings editor window missing first responder") }
        guard editor.layout.order.count == 10 else { fail("settings row count \(editor.layout.order.count)") }
        // 设置页 key view loop：表格 → 复选框 → 上移/下移 → 恢复默认 → 完成，逐环可达。
        guard let firstRowView = editor.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? GLMCardSettingRowView else { fail("settings row view missing") }
        guard editor.table.nextKeyView === firstRowView.checkbox,
              firstRowView.checkbox.nextKeyView === firstRowView.upButton,
              firstRowView.upButton.nextKeyView === firstRowView.downButton else { fail("settings key loop broken") }
        // 拖放数据边界：七行 writer 只写本表卡片 ID；validateDrop 接受本表、拒绝外部文本与外部来源。
        // 注意：这是直接调用 table data source 方法的模型级验证，真实鼠标拖拽由 Cua 验收（Task 7）。
        guard let table = allViews(editor).compactMap({ $0 as? NSTableView }).first,
              table.dataSource === editor else { fail("settings table missing") }
        for row in editor.layout.order.indices {
            guard let item = editor.tableView(table, pasteboardWriterForRow: row) as? NSPasteboardItem,
                  let raw = item.string(forType: .string),
                  GLMPanelCardID(rawValue: raw) == editor.layout.order[row] else { fail("drag writer row \(row)") }
        }
        func dragInfo(_ text: String, source: AnyObject?) -> GLMStubDraggingInfo {
            let pb = NSPasteboard(name: NSPasteboard.Name("glm.card-settings-test.\(UUID().uuidString)"))
            pb.clearContents()
            pb.setString(text, forType: .string)
            return GLMStubDraggingInfo(pasteboard: pb, source: source)
        }
        guard editor.tableView(table, validateDrop: dragInfo(GLMPanelCardID.quota.rawValue, source: table), proposedRow: 0, proposedDropOperation: .above) == .move else { fail("valid card drag rejected") }
        guard editor.tableView(table, validateDrop: dragInfo("外部文本不是卡片", source: table), proposedRow: 0, proposedDropOperation: .above) == [] else { fail("external text drag accepted") }
        guard editor.tableView(table, validateDrop: dragInfo(GLMPanelCardID.quota.rawValue, source: nil), proposedRow: 0, proposedDropOperation: .above) == [] else { fail("foreign source drag accepted") }
        // 首行上移、末行下移按钮必须禁用
        guard let quotaUp = buttonWithID("CardMoveUp.quota"), !quotaUp.isEnabled else { fail("first row up must be disabled") }
        guard let cacheDown = buttonWithID("CardMoveDown.cache"), !cacheDown.isEnabled else { fail("last row down must be disabled") }
        // 真实复选框事件：隐藏 MCP，其余卡片保持显示
        guard let mcpToggle = buttonWithID("CardToggle.mcp") else { fail("mcp toggle missing") }
        mcpToggle.performClick(nil)
        guard editor.layout.isVisible(.mcp) == false else { fail("mcp not hidden via checkbox") }
        guard editor.layout.visibleOrder == [.quota, .peak, .resetCards, .usage, .daily, .cycle, .history, .speed, .cache] else { fail("hide touched other cards") }
        // 真实上移按钮事件：每日用量上移一格
        guard let dailyUp = buttonWithID("CardMoveUp.daily") else { fail("daily up button missing") }
        dailyUp.performClick(nil)
        // editor.layout.order 含隐藏中的 mcp（隐藏只影响 visibleOrder），期望序列保留 .mcp
        guard editor.layout.order == [.quota, .peak, .resetCards, .daily, .usage, .cycle, .history, .mcp, .speed, .cache] else { fail("daily not moved via button \(editor.layout.order.map(\.rawValue))") }
        // 真实「完成」按钮：退出设置页并应用布局到实际卡片
        guard let doneButton = allViews(panelController.view).compactMap({ $0 as? NSButton }).first(where: { $0.title == "完成" }) else { fail("done button missing") }
        doneButton.performClick(nil)
        guard !showingCardSettings else { fail("settings did not close") }
        guard cardOrder() == ["quota", "peak", "resetCards", "daily", "usage", "cycle", "history", "speed", "cache"] else { fail("settings changes not applied \(cardOrder())") }
        // 重开设置页：必须重建新视图、保留内存布局与开关状态
        showCardSettings()
        guard let reopenedEditor = editorView() else { fail("reopened settings view missing") }
        guard reopenedEditor !== editor else { fail("settings view was not rebuilt") }
        guard reopenedEditor.layout.isVisible(.mcp) == false else { fail("hidden state lost on rebuild") }
        guard let reopenedMcpToggle = buttonWithID("CardToggle.mcp"), reopenedMcpToggle.state == .off else { fail("toggle state lost on reopen") }
        finishCardSettings()
        // 关闭再打开 Popover：回到正常面板且布局不变
        popover.performClose(nil)
        if !popover.isShown { togglePanel() }
        var reopenWait = 0.0
        while !popover.isShown && reopenWait < 2.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            reopenWait += 0.1
            if !popover.isShown { togglePanel() }
        }
        guard popover.isShown else { fail("popover did not reopen") }
        guard showingCardSettings == false else { fail("settings leaked after popover reopen") }
        guard cardOrder() == ["quota", "peak", "resetCards", "daily", "usage", "cycle", "history", "speed", "cache"] else { fail("layout lost after popover reopen \(cardOrder())") }
        restoreDefaultPanelLayout()
        guard cardOrder() == expectedDefault else { fail("restore default \(cardOrder())") }
        guard UserDefaults.standard.data(forKey: GLMPanelLayout.defaultsKey) == productionLayoutData else { fail("preview wrote production layout defaults") }
        print("GLM card settings test: PASS (default layout, unified menu, settings editor, dynamic key chain, scroll clamping, drag data boundary)")
        exit(0)
    }

    // 面板增量渲染回归（L1：无变化跳过 + 关闭期标脏；假数据 + 隔离预览，绝不读真实凭据）。
    // 断言重建计数器：旧实现每轮 updateUI 无条件整棵拆建、面板关着也拆建，
    // 以下「显示中无变化不重建」「关闭期变化不拆建只标脏」两条在旧实现下必然失败。
    // 面板增量渲染回归（L1 无变化跳过 + 关闭期标脏；L2 逐卡增量 + 焦点恢复 + hover 残留）。
    // 假数据 + 隔离预览，绝不读真实凭据。断言重建/逐卡计数器：
    // - 旧实现（每轮 updateUI 无条件整棵拆建）下「无变化不重建」「关闭期不拆建只标脏」必红；
    // - Stage 1（无变化跳过但整棵重建）下「数值变化只换目标卡」「焦点在被替换卡内恢复」必红。
    private func testPreviewPanelPerf() {
        func fail(_ message: String) -> Never {
            fputs("GLM panel perf test: FAIL \(message)\n", stderr)
            exit(1)
        }
        func allViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(allViews) }
        func texts(_ root: NSView) -> [String] { allViews(root).compactMap { ($0 as? NSTextField)?.stringValue } }
        func waitOpen() {
            var waited = 0.0
            while !popover.isShown && waited < 2.0 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                waited += 0.1
                if !popover.isShown { togglePanel() }
            }
            guard popover.isShown, panelController.view.window != nil else { fail("panel did not open") }
        }
        // 悬停高亮 ⇔ 真实光标在视图窗口帧内：替换后旧视图被丢弃，新视图由 87bf270 的
        // enter 实时光标校验 + updateTrackingAreas 自查兜底，替换不允许产生 hover 残留
        func assertNoHoverResidue(_ context: String) {
            for view in allViews(panelController.view) {
                guard let action = view as? GLMPanelAction, action.isHoveredForTesting else { continue }
                if let frame = action.window?.frame, frame.contains(NSEvent.mouseLocation) { continue }
                fail("\(context): hover residue on '\(action.title)' while cursor outside")
            }
        }
        waitOpen()
        // A. 显示中无变化刷新：不重建、不换卡（旧实现每轮 updateUI 都拆建 → 此处必红）
        let baseline = panelRebuildCount
        let baselineCounts = panelCardRefreshCounts
        for _ in 0..<3 { updateUI() }
        guard panelRebuildCount == baseline else { fail("unchanged refresh rebuilt panel \(panelRebuildCount - baseline) times") }
        guard statusItem.button?.image != nil else { fail("menubar image missing after panel skip") }
        for id in GLMPanelCardID.allCases {
            guard (panelCardRefreshCounts[id] ?? 0) == (baselineCounts[id] ?? 0) else { fail("unchanged refresh touched card \(id)") }
        }
        // B. 显示中数值变化（L2）：只替换目标卡，整棵重建计数不变（Stage 1 整棵重建 → 此处必红）
        var entry = usage.fiveHour ?? LimitEntry(label: "5 小时窗口", isFiveHour: true, limit: 2000, used: 0, remaining: 2000, usedRatio: 0, reset: nil)
        entry.used = 1100; entry.remaining = 900; entry.usedRatio = 0.55
        usage.fiveHour = entry
        updateUI()
        guard panelRebuildCount == baseline else { fail("quota value change rebuilt whole panel") }
        guard (panelCardRefreshCounts[.quota] ?? 0) == (baselineCounts[.quota] ?? 0) + 1 else { fail("quota card not refreshed") }
        for id in GLMPanelCardID.allCases where id != .quota {
            guard (panelCardRefreshCounts[id] ?? 0) == (baselineCounts[id] ?? 0) else { fail("quota value change touched card \(id)") }
        }
        guard texts(panelController.view).contains(where: { $0 == "45%" }) else { fail("fresh percent missing after quota refresh") }
        assertNoHoverResidue("after quota card replace")
        // C. 关闭期变化：不拆建、只标脏；打开即最新（整树重建）
        popover.performClose(nil)
        var closedWait = 0.0
        while popover.isShown && closedWait < 2.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            closedWait += 0.1
        }
        guard !popover.isShown else { fail("panel did not close") }
        var week = usage.week ?? LimitEntry(label: "7 天额度", isFiveHour: false, limit: 10000, used: 0, remaining: 10000, usedRatio: 0, reset: nil)
        week.used = 0; week.remaining = 10000; week.usedRatio = 0
        usage.week = week
        updateUI()
        guard panelRebuildCount == baseline else { fail("closed-period change rebuilt panel") }
        guard panelDirty else { fail("closed-period change not marked dirty") }
        togglePanel()
        waitOpen()
        guard panelRebuildCount == baseline + 1 else { fail("dirty open did not rebuild") }
        guard texts(panelController.view).contains(where: { $0 == "100%" }) else { fail("dirty open did not show fresh value") }
        guard !panelDirty else { fail("dirty flag not cleared after rebuild") }
        // D. 展开/收起：结构性变化必须立即整棵重排（force 路径），全部可见卡计数 +1
        let beforeToggle = panelRebuildCount
        let toggleCounts = panelCardRefreshCounts
        toggleMCP()
        guard panelRebuildCount == beforeToggle + 1 else { fail("expand did not rebuild immediately") }
        for id in panelLayout.visibleOrder {
            guard (panelCardRefreshCounts[id] ?? 0) == (toggleCounts[id] ?? 0) + 1 else { fail("structural rebuild skipped card \(id)") }
        }
        toggleMCP()
        guard panelRebuildCount == beforeToggle + 2 else { fail("collapse did not rebuild immediately") }
        // E. L2 焦点恢复：焦点在被替换卡内部时，替换后必须在新树中按稳定身份找回等价视图。
        // 锁屏/失焦拿不到 key window 时如实失败，不得跳过或报通过。
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        guard let window = panelController.view.window else { fail("panel window missing") }
        guard window.isKeyWindow else { fail("panel window is not key (locked screen?); focus restore unverified") }
        func findDailyCanvas(_ root: NSView) -> GLMDailyChartCanvas? {
            if let canvas = root as? GLMDailyChartCanvas { return canvas }
            for child in root.subviews { if let found = findDailyCanvas(child) { return found } }
            return nil
        }
        let countBeforeFocusSection = panelRebuildCount
        guard let canvas = findDailyCanvas(panelController.view) else { fail("daily canvas missing") }
        window.makeFirstResponder(canvas)
        guard window.firstResponder === canvas else { fail("daily canvas did not take focus") }
        let dailyCountBefore = panelCardRefreshCounts[.daily] ?? 0
        var buckets = usage.dailyTokens ?? (0..<30).map {
            GLMDayBucket(day: Date().addingTimeInterval(Double($0 - 29) * 86_400), tokens: Double($0))
        }
        if let last = buckets.last {
            buckets[buckets.count - 1] = GLMDayBucket(day: last.day, tokens: (last.tokens ?? 0) + 123_456)
        }
        usage.dailyTokens = buckets
        updateUI()
        guard (panelCardRefreshCounts[.daily] ?? 0) == dailyCountBefore + 1 else { fail("daily card not refreshed") }
        guard panelRebuildCount == countBeforeFocusSection else { fail("daily value change rebuilt whole panel") }
        guard let newCanvas = findDailyCanvas(panelController.view), newCanvas !== canvas else { fail("daily card not replaced") }
        guard window.firstResponder === newCanvas else {
            fail("focus not restored into replaced card (firstResponder=\(String(describing: window.firstResponder)))")
        }
        assertNoHoverResidue("after daily card replace")
        // F. 替换后强制刷新 tracking area（87bf270 自查路径）仍无 hover 残留
        for view in allViews(panelController.view) {
            (view as? GLMPanelAction)?.updateTrackingAreas()
        }
        assertNoHoverResidue("after tracking refresh")
        print("GLM panel perf test: PASS (unchanged-skip, per-card replace, closed-period dirty + open-fresh, focus restore, no hover residue, structural rebuild)")
        exit(0)
    }

    private func testDailyInteraction() {
        func fail(_ message: String) -> Never {
            fputs("GLM daily test: FAIL \(message)\n", stderr)
            try? "FAIL \(message)".write(toFile: "/tmp/glm_daily_test_result.txt", atomically: true, encoding: .utf8)
            exit(1)
        }
        // 前一实例刚退出时 popover 偶发未及弹出：重试打开并轮询等待（≤2s），避免启动竞态误报
        if !popover.isShown { togglePanel() }
        var waited = 0.0
        while !popover.isShown && waited < 2.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            waited += 0.1
            if !popover.isShown { togglePanel() }
        }
        // 测试前置条件：popover 窗口必须成为 key window，否则键盘事件（Tab）会被整体
        // 丢弃（2026-11-07 实测）。非激活 app 不允许持有 key window：先激活应用；
        // popover 若在激活前已弹出，其窗口不会事后补拿 key，需关掉重开（重开须在
        // 捕获视图引用之前，重开后引用才是新视图）。只修测试前置条件，不改断言本身。
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        if !(panelController.view.window?.isKeyWindow ?? false) {
            popover.performClose(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            togglePanel()
            var keyWait = 0.0
            while (panelController.view.window?.isKeyWindow != true) && keyWait < 2.0 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                keyWait += 0.1
                if !popover.isShown { togglePanel() }
            }
        }
        guard popover.isShown, let window = panelController.view.window, window.isKeyWindow else {
            fail("opening/key-window")
        }
        func findView<T: NSView>(_ root: NSView, _ type: T.Type) -> T? {
            if let match = root as? T { return match }
            for child in root.subviews {
                if let match = findView(child, type) { return match }
            }
            return nil
        }
        func findLabel(_ root: NSView, _ identifier: NSUserInterfaceItemIdentifier) -> NSTextField? {
            if root is NSTextField && root.identifier == identifier { return root as? NSTextField }
            for child in root.subviews {
                if let match = findLabel(child, identifier) { return match }
            }
            return nil
        }
        guard let canvas = findView(panelController.view, GLMDailyChartCanvas.self),
              let dateLabel = findLabel(panelController.view, GLMDailyUsageSectionView.dateLabelIdentifier),
              let valueLabel = findLabel(panelController.view, GLMDailyUsageSectionView.valueLabelIdentifier) else {
            fail("daily section views missing")
        }
        let buckets = canvas.dayBuckets
        guard buckets.count == 30 else { fail("bucket count \(buckets.count)") }
        // Exercise actual AppKit layout, not only the pure width predicate.
        // This host is outside the visible window so it cannot disturb the UI.
        let probeHost = NSView(frame: NSRect(x: -1000, y: 0, width: 220, height: 100))
        window.contentView?.addSubview(probeHost)
        let probeStrip = GLMComparisonStrip(pairs: [("日环比", .added("新增 999.99B")), ("7日环比", .insufficient)])
        probeHost.addSubview(probeStrip)
        NSLayoutConstraint.activate([
            probeStrip.leadingAnchor.constraint(equalTo: probeHost.leadingAnchor),
            probeStrip.trailingAnchor.constraint(equalTo: probeHost.trailingAnchor),
            probeStrip.topAnchor.constraint(equalTo: probeHost.topAnchor)
        ])
        func chips(_ view: NSView) -> [GLMDeltaChip] {
            (view as? GLMDeltaChip).map { [$0] } ?? view.subviews.flatMap { chips($0) }
        }
        probeHost.layoutSubtreeIfNeeded()
        probeStrip.needsLayout = true; probeStrip.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        guard abs(probeStrip.frame.height - 44) < 0.5 else {
            fail("narrow long chip must use two rows: frame=\(probeStrip.frame), fitting=\(probeStrip.fittingSize), widths=\(chips(probeStrip).map { $0.intrinsicContentSize.width })")
        }
        let probeChips = chips(probeStrip)
        guard probeChips.count == 2,
              probeChips.allSatisfy({ $0.valueLabel.frame.width + 0.5 >= $0.valueLabel.intrinsicContentSize.width }) else {
            fail("narrow long chip clipped its value")
        }
        probeHost.setFrameSize(NSSize(width: 280, height: 100))
        probeHost.layoutSubtreeIfNeeded()
        probeStrip.needsLayout = true; probeStrip.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        guard abs(probeStrip.frame.height - 30) < 0.5 else { fail("wide chip must return to one row") }
        let detachedLabel = GLMAnimatedTokenLabel { "\(Int($0)) Token" }
        probeHost.addSubview(detachedLabel)
        detachedLabel.setTokens(100, animated: false)
        detachedLabel.setTokens(200, animated: true)
        guard detachedLabel.accessibilityValue() == "200 Token" else { fail("animation AX target must be immediate") }
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           !detachedLabel.isAnimating { fail("attached label did not animate") }
        detachedLabel.removeFromSuperview()
        guard !detachedLabel.isAnimating, detachedLabel.stringValue == "200 Token" else {
            fail("detached label must stop timer and settle")
        }
        probeHost.removeFromSuperview()
        print("GLM_DAILY_TEST chip-two-row-layout-and-animation-detach: PASS")
        window.acceptsMouseMovedEvents = true
        canvas.scrollToVisible(canvas.bounds)
        panelController.view.layoutSubtreeIfNeeded()
        func sendMouse(_ type: NSEvent.EventType, atViewPoint point: NSPoint) {
            let location = canvas.convert(point, to: nil)
            if type == .leftMouseDown, let content = window.contentView {
                let hit = content.hitTest(content.convert(location, from: nil))
                print("GLM_DAILY_TEST click-target: key=\(window.isKeyWindow) canvas=\(hit === canvas) location=\(location) visible=\(canvas.visibleRect)")
            }
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: type == .leftMouseDown ? 1 : 0, pressure: 1) else {
                fail("cannot create \(type.rawValue) event")
            }
            NSApp.sendEvent(event)
        }
        func sendKey(_ keyCode: UInt16, characters: String = "") {
            let location = NSPoint(x: 10, y: 10)
            guard let event = NSEvent.keyEvent(with: .keyDown, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                keyCode: keyCode) else {
                fail("cannot create key event")
            }
            NSApp.sendEvent(event)
        }
        func hover(_ index: Int, edge: Bool = false) {
            let column = canvas.bounds.width / 30
            let x = column * CGFloat(index) + (edge ? column - 0.5 : 1)
            sendMouse(.mouseMoved, atViewPoint: NSPoint(x: x, y: canvas.bounds.midY))
        }
        func verify(_ step: String, index: Int) {
            let bucket = buckets[index]
            let expectedDate = GLMDailyUsageSectionView.dayText(for: bucket.day)
            let expectedValue = bucket.tokens.map { "\(Fmt.tokens($0)) Token" } ?? "数据不足"
            guard dateLabel.stringValue == expectedDate else {
                fail("\(step): date \(dateLabel.stringValue) != \(expectedDate)")
            }
            guard let animatedLabel = valueLabel as? GLMAnimatedTokenLabel,
                  animatedLabel.accessibilityValue() as? String == expectedValue else { fail("\(step): AX target") }
            if bucket.tokens == nil && valueLabel.stringValue != expectedValue { fail("\(step): missing must be immediate") }
            let deadline = ProcessInfo.processInfo.systemUptime + 0.8
            while (valueLabel.stringValue != expectedValue || animatedLabel.isAnimating) && ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            guard valueLabel.stringValue == expectedValue && !animatedLabel.isAnimating else {
                fail("\(step): value \(valueLabel.stringValue) != \(expectedValue)")
            }
            print("GLM_DAILY_TEST \(step): \(expectedDate) \(expectedValue)")
            fflush(stdout)
        }
        // 用 DispatchMain 上的异步链执行（事件需要主循环处理窗口）
        typealias Step = () -> Void
        var steps: [Step] = []
        steps.append {
            // 键盘可达性：不点击、不强设 first responder，模拟 Full Keyboard Access 下
            // Tab 沿 key view loop 走到柱图（面板已显式接线「用量情况」→ 柱图 → 「MCP 工具」）
            var reached = canvas === window.firstResponder
            for _ in 0..<20 where !reached {
                sendKey(48, characters: "\t")   // Tab
                reached = canvas === window.firstResponder
            }
            guard reached else {
                fail("canvas not reachable via Tab within 20 hops (firstResponder=\(String(describing: window.firstResponder)), isKeyWindow=\(window.isKeyWindow))")
            }
            print("GLM_DAILY_TEST tab-reachable: PASS")
            fflush(stdout)
        }
        steps.append {
            hover(5)
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
               let label = valueLabel as? GLMAnimatedTokenLabel, buckets[5].tokens != nil,
               buckets[5].tokens != buckets.last?.tokens, !label.isAnimating { fail("hover did not animate") }
            print("GLM_DAILY_DEBUG selected=\(canvas.selectedIndex) firstResponder=\(String(describing: window.firstResponder)) canvasInWindow=\(canvas.convert(canvas.bounds, to: nil)) acceptsMoved=\(window.acceptsMouseMovedEvents) tracking=\(canvas.trackingAreas.count)")
            verify("hover-day", index: 5)
        }
        steps.append { hover(10); verify("hover-zero-day", index: 10) }            // 零值日可命中
        steps.append { hover(17); verify("hover-missing-day", index: 17) }         // 缺失日=数据不足（非 0）
        steps.append { hover(17, edge: true); verify("hover-column-edge", index: 17) }  // 整天宽命中
        steps.append { hover(5); hover(20); verify("hover-retarget", index: 20)
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            verify("hover-retarget-stable", index: 20)
            // Verify exit in the same main-loop turn as the known selection;
            // a later test step could receive a genuine hardware hover first.
            // NSEvent.mouseEventWithType 只接受 MouseMask/MouseMoved；离开事件须用
            // enterExitEvent 合成（与真实 tracking-area 离开事件同类型）
            let location = canvas.convert(NSPoint(x: -50, y: -50), to: nil)
            guard let exitEvent = NSEvent.enterExitEvent(with: .mouseExited, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, trackingNumber: 1, userData: nil) else {
                fail("cannot create exit event")
            }
            NSApp.sendEvent(exitEvent)
            // 离开图表保留最后选中值
            guard canvas.selectedIndex == 20,
                  dateLabel.stringValue == GLMDailyUsageSectionView.dayText(for: buckets[20].day) else {
                fail("mouse-exited: selection jumped to index \(canvas.selectedIndex), date \(dateLabel.stringValue)")
            }
            print("GLM_DAILY_TEST mouse-exited-keeps-selection: PASS"); fflush(stdout)
        }
        steps.append {
            sendMouse(.leftMouseDown, atViewPoint: NSPoint(x: canvas.bounds.width / 30 * 22 + 1, y: canvas.bounds.midY))
            sendMouse(.leftMouseUp, atViewPoint: NSPoint(x: canvas.bounds.width / 30 * 22 + 1, y: canvas.bounds.midY))
        }
        steps.append { verify("click-select", index: 22) }
        steps.append {
            _ = window.makeFirstResponder(canvas)
            guard canvas === window.firstResponder else {
                fail("canvas first responder")
            }
            sendKey(123)   // ←
        }
        steps.append { verify("key-left", index: 21) }
        steps.append { sendKey(124) }   // →
        steps.append { sendKey(124) }   // →
        steps.append {
            verify("key-right-x2", index: 23)
            guard let accessibilityText = canvas.accessibilityValue() as? String, !accessibilityText.isEmpty else {
                fail("accessibility value empty")
            }
            self.togglePanel()
            self.togglePanel()
        }
        steps.append {
            guard let reopenedCanvas = findView(self.panelController.view, GLMDailyChartCanvas.self),
                  let reopenedDate = findLabel(self.panelController.view, GLMDailyUsageSectionView.dateLabelIdentifier),
                  reopenedCanvas.selectedIndex == buckets.count - 1,
                  reopenedDate.stringValue == GLMDailyUsageSectionView.dayText(for: buckets[buckets.count - 1].day) else {
                fail("reopened panel did not select latest day")
            }
            print("GLM_DAILY_TEST reopen-selects-latest: PASS")
            print("GLM daily test: PASS (hover hit columns, zero/missing readable, exit keeps selection, click, keyboard, a11y, reopen)")
            fflush(stdout)
            try? "PASS".write(toFile: "/tmp/glm_daily_test_result.txt", atomically: true, encoding: .utf8)
            exit(0)
        }
        func runStep(_ index: Int) {
            guard index < steps.count else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self = self, self.popover.isShown else { fail("popover closed mid-test") }
                guard window.isKeyWindow else { fail("key window lost before step \(index); native event delivery unverified") }
                steps[index]()
                runStep(index + 1)
            }
        }
        runStep(0)
    }

    // MARK: 开机自启（LaunchAgent）
    //
    // 决策矩阵与受控重启见 Sources/GLMLaunchAgent.swift。需要受控重启的两种结果
    // 先弹三键确认：立即重启并生效（helper 托底重启）/ 仅保存偏好（旧行为，下次
    // 登录或更新生效）/ ESC 取消不动；其余结果直接落盘并提示。

    private func isLoginItemEnabled() -> Bool {
        FileManager.default.fileExists(atPath: GLMLaunchAgent.plistPath)
    }

    /// 偏好落盘：与 scripts/update.sh 恢复分支同款定义；写入前确保目录存在
    private func writeLaunchAgentPlist(executablePath: String) {
        try? FileManager.default.createDirectory(
            atPath: NSHomeDirectory() + "/Library/LaunchAgents", withIntermediateDirectories: true)
        try? GLMLaunchAgent.plistContent(executablePath: executablePath)
            .write(toFile: GLMLaunchAgent.plistPath, atomically: true, encoding: .utf8)
    }

    private func applyLoginPreference(turningOn: Bool) {
        if turningOn {
            writeLaunchAgentPlist(executablePath: Bundle.main.executablePath ?? "")
        } else {
            try? FileManager.default.removeItem(atPath: GLMLaunchAgent.plistPath)
        }
    }

    /// ⚙ 设置菜单入口：item 的 state 表示当前生效状态，点击即翻转
    @objc private func onToggleLoginFromMenu(_ sender: NSMenuItem) {
        toggleLogin(wantEnabled: sender.state != .on)
    }

    /// 开机自启开关主体（唯一入口在 ⚙ 设置菜单）。所有落盘分支都会记录「用户已
    /// 显式选择」，此后启动不再套用默认开启。
    private func toggleLogin(wantEnabled: Bool) {
        if preview { setUpdateMessage("预览模式不会修改开机自启"); return }
        let action = GLMLaunchAgent.decide(
            wantEnabled: wantEnabled,
            state: GLMLaunchAgent.probe(binaryPath: Bundle.main.executablePath ?? ""))
        switch action {
        case .writeAndBootstrap, .removeAndRelaunch:
            presentLoginRestartConfirmation(action)
        case .writeSynced:
            recordExplicitLoginChoice()
            applyLoginPreference(turningOn: true)
            setUpdateMessage("已开启开机自启（当前实例已由 launchd 接管，立即生效）", dismissAfter: 4)
        case .removeOnly:
            recordExplicitLoginChoice()
            applyLoginPreference(turningOn: false)
            setUpdateMessage("已关闭开机自启（当前无受管任务，无需重启）", dismissAfter: 4)
        case .writeForeignConflict, .removeForeignConflict:
            recordExplicitLoginChoice()
            applyLoginPreference(turningOn: action == .writeForeignConflict)
            setUpdateMessage("系统已加载的同名任务指向其他副本，本会话不改动 launchd 状态；偏好已保存",
                             dismissAfter: 8)
        }
    }

    /// 显式选择标记：plist 不存在无法区分「从未开启」与「显式关闭」，
    /// 存在此标记后启动默认开启逻辑永不触发。
    private func recordExplicitLoginChoice() {
        UserDefaults.standard.set(true, forKey: GLMLaunchAgent.explicitChoiceDefaultsKey)
    }

    /// 受控重启方向的三键确认：主键立即重启并生效，副键仅保存偏好（旧行为），ESC 取消不动
    private func presentLoginRestartConfirmation(_ action: GLMLaunchAgent.Action) {
        let turningOn = action == .writeAndBootstrap
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = turningOn ? "开启开机自启？" : "关闭开机自启？"
        alert.informativeText = turningOn
            ? "立即生效需要退出当前实例，由 launchd 接管后重新拉起，菜单栏图标会短暂消失后恢复。\n也可以仅保存偏好，下次登录时生效。"
            : "立即生效需要退出当前实例、解除 launchd 接管后自动重新打开（本次会话继续使用）。\n也可以仅保存偏好，下次登录时生效。"
        alert.alertStyle = turningOn ? .informational : .warning
        alert.addButton(withTitle: "立即重启并生效")
        alert.addButton(withTitle: "仅保存偏好")
        alert.addButton(withTitle: "取消")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            recordExplicitLoginChoice()
            applyLoginPreference(turningOn: turningOn)
            let execName = ((Bundle.main.executablePath ?? "") as NSString).lastPathComponent
            let procName = execName.isEmpty
                ? GLMLaunchAgent.processName(forAppPath: Bundle.main.bundlePath)
                : execName
            let spawned = GLMLaunchAgent.spawnExitHelper(
                direction: turningOn ? .bootstrap : .bootoutThenOpen,
                waitingPID: ProcessInfo.processInfo.processIdentifier,
                appPath: Bundle.main.bundlePath,
                processName: procName)
            guard spawned else {
                setUpdateMessage("无法安排受控重启，已仅保存偏好（下次登录生效）", dismissAfter: 6)
                return
            }
            // helper 会轮询等待本进程消失；让弹窗闭合与状态写盘收尾完成后再正常退出
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
        case .alertSecondButtonReturn:
            recordExplicitLoginChoice()
            applyLoginPreference(turningOn: turningOn)
            setUpdateMessage(turningOn ? "已开启开机自启（下次登录生效）" : "已关闭开机自启（下次登录生效）",
                             dismissAfter: 4)
        default:
            // 取消不动：未写/删 plist，状态未变；菜单 item 状态在下次弹出时重建
            break
        }
    }

    private var connectingPlan = false

    @objc private func onRepairConnection() {
        switch GLMConnectionRecovery.action(quotaError: usage.quotaError, resetError: usage.resetCardsError) {
        case .unlock: onUnlockCredentials()
        case .settings: onConnectPlan()
        case .none: if !preview { refresh(tokens: true, manual: true) }
        }
    }

    /// Interactive authorization is restricted to the credential source that is locked.
    @objc private func onUnlockCredentials() {
        if preview { setUpdateMessage("预览模式：解锁凭据，不访问真实钥匙串", dismissAfter: 3); return }
        NSApp.activate(ignoringOtherApps: true)
        let savedOK = usage.quotaError == CredStore.keychainUnavailableMessage && CredStore.unlockSavedKey()
        let systemLocked = usage.quotaError == CredStore.v2LockedMessage || usage.resetCardsError == CredStore.v2LockedMessage
        let systemOK = systemLocked && CredStore.unlockZCodeKey()
        if savedOK || systemOK {
            setUpdateMessage("凭据已解锁，正在恢复自动读取", dismissAfter: 4)
            presentPanelForFeedback(trigger: .modalReturn)
            refresh(tokens: true, manual: true)
        } else {
            setUpdateMessage("钥匙串解锁被拒绝，可重试或点击顶部「GLM 用量」打开连接设置", dismissAfter: 8)
            presentPanelForFeedback(trigger: .modalReturn)
        }
    }

    @objc private func onConnectPlan() {
        guard !connectingPlan else { return }
        if !preview && ProcessInfo.processInfo.environment[CredStore.envKey]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            setUpdateMessage("当前由 GLM_API_KEY 指定套餐，请先移除该环境变量再连接", dismissAfter: 6)
            presentPanelForFeedback(trigger: .modalReturn)
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "连接设置"
        alert.informativeText = "默认自动读取 ZCode。仅在自动读取不可用或需要切换来源时，填写套餐 API Key；验证成功后安全保存在本机钥匙串。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "套餐 API Key"
        alert.accessoryView = field
        alert.addButton(withTitle: "验证并连接")
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "获取 API Key")
        // 解锁入口覆盖两类钥匙串条目：本应用的已保存连接、ZCode 新版凭据的系统密钥
        let canUnlock = !preview && GLMConnectionRecovery.action(quotaError: usage.quotaError, resetError: usage.resetCardsError) == .unlock
        if canUnlock { alert.addButton(withTitle: "解锁凭据") }
        if canUnlock {
            alert.informativeText = "粘贴套餐 API Key，或选「解锁凭据」恢复自动读取（首次会弹钥匙串授权，请点「始终允许」）。"
        }
        // 已连接时可放弃手动连接，回退到 ZCode 凭据库自动读取（enc:v2 解密可用后的推荐模式）
        let canDisconnect = !preview && CredStore.isSavedKeyActive
        if canDisconnect { alert.addButton(withTitle: "断开连接，改用自动读取") }
        alert.window.initialFirstResponder = field
        let response = alert.runModal()
        if canUnlock && response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 3 {
            onUnlockCredentials()
            return
        }
        if canDisconnect && response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + (canUnlock ? 4 : 3) {
            CredStore.forgetSavedKey()
            bindHistoryContext(nil)
            setUpdateMessage("已断开连接，改用 ZCode 凭据自动读取", dismissAfter: 5)
            presentPanelForFeedback(trigger: .modalReturn)
            refresh(tokens: true, manual: true)
            return
        }
        if preview { setUpdateMessage("预览模式：不连接真实套餐", dismissAfter: 3); return }
        if response == .alertThirdButtonReturn {
            if let url = URL(string: "https://bigmodel.cn/coding-plan/personal/overview") { NSWorkspace.shared.open(url) }
            return
        }
        guard response == .alertFirstButtonReturn else { return }
        let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.stringValue = ""
        guard !key.isEmpty else {
            setUpdateMessage("请输入套餐 API Key", dismissAfter: 4)
            presentPanelForFeedback(trigger: .modalReturn)
            return
        }
        guard !key.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) else {
            setUpdateMessage("请只粘贴套餐 API Key", dismissAfter: 4)
            presentPanelForFeedback(trigger: .modalReturn)
            return
        }
        connectingPlan = true
        setUpdateMessage("正在验证套餐…")
        presentPanelForFeedback(trigger: .modalReturn)
        Fetcher.fetchQuota(apiKey: key, rawKey: true) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.connectingPlan = false
                switch GLMPlanConnection.commit(result, key: key, save: { GLMPlanKeychain.save($0) }) {
                case .invalid:
                    self.setUpdateMessage("验证失败，请检查套餐 API Key 和网络后重试", dismissAfter: 8)
                    self.presentPanelForFeedback(trigger: .asyncCallback)
                    return
                case .saveFailed:
                    self.setUpdateMessage("无法保存到钥匙串，请解锁或允许访问后重试", dismissAfter: 8)
                    self.presentPanelForFeedback(trigger: .asyncCallback)
                    return
                case .connected: break
                }
                let changed = self.planCredential != SHA256.hash(data: Data(key.utf8)) || !CredStore.isSavedKeyActive
                CredStore.useSavedKey(key)
                if changed {
                    self.usage = UsageData()
                    self.fiveHourLastOK = nil; self.weekLastOK = nil
                    self.tokensTodayLastOK = nil; self.tokens7dLastOK = nil; self.tokens30dLastOK = nil
                    self.dailyLastOK = nil; self.toolsLastOK = nil
                    self.fiveHourCardsLastOK = nil; self.weekCardsLastOK = nil
                    self.subscriptionLastOK = nil; self.planLevelLastOK = nil
                    self.dailySelectedIndex = nil
                }
                self.bindPlanCredential(key)
                self.bindHistoryContext(CredStore.loadPlanCredentialTyped().context)
                self.lastAttemptAt = Date()
                self.applyQuota(result)
                self.setUpdateMessage("套餐已连接，正在刷新", dismissAfter: 5)
                self.presentPanelForFeedback(trigger: .asyncCallback)
                self.refresh(tokens: true, manual: true)
            }
        }
    }

    @objc private func onRefresh() {
        if preview {
            if previewPopover {
                // 离线预览「刷新中…」按钮态：仅内存置位 0.3s（不触网、不写生产 UserDefaults）
                setManualRefreshInFlight(true)
                setUpdateMessage("正在刷新预览…")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self = self else { return }
                    self.setManualRefreshInFlight(false)
                    self.setUpdateMessage("预览数据已刷新")
                }
            } else { setUpdateMessage("预览数据已刷新") }
            return
        }
        forceDailyCreditsNext = true   // 手动刷新立即拉每日 credits（绕过 5 分钟节流）
        refresh(tokens: true, manual: true)
    }

    // 更新检查完成后无条件重建菜单：横幅出现/消失都靠它自愈（刷新周期 ≤10s 也会兜底重建）
    private func checkForUpdate() {
        UpdateChecker.shared.check { [weak self] in self?.updateUI() }
    }

    private func testUpdatePreview() {
        func fail(_ message: String) -> Never { fputs("GLM update preview: FAIL \(message)\n", stderr); exit(1) }
        func buttons(_ view: NSView) -> [NSButton] { ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap { buttons($0) } }
        func textScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.documentView is NSTextView { return scroll }
            for child in view.subviews { if let result = textScroll(child) { return result } }; return nil
        }
        panelController.view.layoutSubtreeIfNeeded()
        panelScroll.layoutSubtreeIfNeeded()
        let cards = panelRoot.arrangedSubviews.compactMap { $0 as? GLMPanelCard }
        guard !cards.isEmpty else { fail("missing cards") }
        for card in cards {
            let frame = panelController.view.convert(card.bounds, from: card)
            let left = frame.minX
            let right = panelController.view.bounds.width - frame.maxX
            guard abs(left - 16) < 1, abs(right - 16) < 1 else { fail("card margins: left=\(left) right=\(right), expected 16") }
        }
        updateConfirmation = ("v99.0.0", Array(repeating: "- 版本更新说明，测试较长内容可以滚动查看。", count: 50).joined(separator: "\n"))
        buildPanel(); panelController.view.layoutSubtreeIfNeeded()
        guard let scroll = textScroll(panelRoot), let document = scroll.documentView, document.frame.height > scroll.contentView.bounds.height else { fail("long notes not scrollable") }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.frame.height - scroll.contentView.bounds.height))
        guard scroll.contentView.bounds.origin.y > 0 else { fail("scroll did not move") }
        rebuildPanel()
        guard textScroll(panelRoot) === scroll, scroll.contentView.bounds.origin.y > 0 else { fail("refresh lost notes position") }
        guard let cancel = buttons(panelRoot).first(where: { $0.title == "取消" }) else { fail("missing cancel") }
        cancel.performClick(nil)
        guard updateConfirmation == nil, !UpdateProgressController.shared.isActive else { fail("cancel started update") }
        updateConfirmation = ("v99.0.0", "测试"); buildPanel()
        guard let install = buttons(panelRoot).first(where: { $0.title == "下载并安装" }) else { fail("missing install") }
        install.performClick(nil)
        guard updateConfirmation == nil, !UpdateProgressController.shared.isActive else { fail("preview started update") }
        updateConfirmation = ("v99.0.0", "测试"); popoverDidClose(Notification(name: NSPopover.didCloseNotification))
        guard updateConfirmation == nil else { fail("close retained confirmation") }
        for style in GLMPanelBackgroundStyle.allCases where style != .liquidGlass || Self.supportsLiquidGlass {
            let item = NSMenuItem(); item.representedObject = style.rawValue; selectBackgroundStyle(item)
            let expected = style.effective(liquidSupported: Self.supportsLiquidGlass, reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
            guard backgroundStyle == style, panelBackground.isHidden == (expected != .solid), panelEffect.isHidden == (expected != .classicMaterial) else { fail("background \(style.rawValue)") }
        }
        print("GLM update preview: PASS (centered cards, scroll, refresh, cancel, preview install, close, backgrounds)"); exit(0)
    }

    private static var supportsLiquidGlass: Bool {
        if #available(macOS 26.0, *) { return true }; return false
    }
    private func applyBackgroundStyle() {
        let style = backgroundStyle.effective(liquidSupported: Self.supportsLiquidGlass,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
        panelBackground.isHidden = style != .solid
        panelEffect.isHidden = style != .classicMaterial
    }
    private func makePanelSettingsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        // 禁用分组标题：小字次级色、无 action、不可点无高亮
        func groupHeader(_ title: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
            return item
        }

        menu.addItem(groupHeader("外观与布局"))

        let cards = NSMenuItem(title: "卡片显示与排序…", action: #selector(showCardSettings), keyEquivalent: "")
        cards.target = self
        cards.isEnabled = !showingCardSettings
        menu.addItem(cards)

        let background = NSMenuItem(title: "背景样式（\(backgroundStyle.title)）", action: nil, keyEquivalent: "")
        let backgroundMenu = NSMenu()
        backgroundMenu.autoenablesItems = false
        for style in GLMPanelBackgroundStyle.allCases {
            let unavailable = style == .liquidGlass && !Self.supportsLiquidGlass
            let item = NSMenuItem(title: unavailable ? "液态玻璃（需 macOS 26+）" : style.title, action: #selector(selectBackgroundStyle(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = style.rawValue; item.state = style == backgroundStyle ? .on : .off; item.isEnabled = !unavailable
            backgroundMenu.addItem(item)
        }
        background.submenu = backgroundMenu
        menu.addItem(background)

        menu.addItem(NSMenuItem.separator())

        menu.addItem(groupHeader("通用设置"))

        let hover = NSMenuItem(title: "悬停自动展开", action: #selector(toggleHoverPanel), keyEquivalent: "")
        hover.target = self
        hover.state = panelHoverEnabled ? .on : .off
        menu.addItem(hover)

        let loginItem = NSMenuItem(title: "开机自启", action: #selector(onToggleLoginFromMenu(_:)), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = isLoginItemEnabled() ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(NSMenuItem.separator())

        let quit = NSMenuItem(title: "退出 GlmUsage", action: #selector(onQuit), keyEquivalent: "q")
        quit.target = self
        quit.keyEquivalentModifierMask = .command
        menu.addItem(quit)
        return menu
    }

    @objc private func showPanelSettingsMenu(_ sender: NSButton) {
        let hadMonitors = localClickMonitor != nil || globalClickMonitor != nil
        if hadMonitors { removeClickMonitors() }
        makePanelSettingsMenu().popUp(positioning: nil, at: NSPoint(x: sender.bounds.maxX, y: -6), in: sender)
        if hadMonitors && popover.isShown { installClickMonitors() }
    }

    @objc private func showCardSettings() {
        showingCardSettings = true
        rebuildPanel(force: true)
        // 打开设置页时接管焦点：否则焦点残留在 ⚙ 设置按钮上，Space 会再次弹出菜单，
        // 菜单跟踪期间 transient Popover 失去 key 被关闭（Cua 真实按键验收发现的缺陷）。
        func scan(_ view: NSView) -> GLMCardSettingsView? {
            if let editor = view as? GLMCardSettingsView { return editor }
            for subview in view.subviews {
                if let found = scan(subview) { return found }
            }
            return nil
        }
        if let editor = scan(panelController.view) {
            panelController.view.window?.makeFirstResponder(editor.initialKeyView)
        }
    }

    @objc private func finishCardSettings() {
        showingCardSettings = false
        rebuildPanel(force: true)
    }
    @objc private func selectBackgroundStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = GLMPanelBackgroundStyle(rawValue: raw), style != .liquidGlass || Self.supportsLiquidGlass else { return }
        backgroundStyle = style
        if !preview { UserDefaults.standard.set(style.rawValue, forKey: GLMPanelBackgroundStyle.defaultsKey) }
        applyBackgroundStyle()
    }
    private var panelHoverEnabled: Bool { GLMPanelHoverPreference.load() }
    @objc private func toggleHoverPanel() {
        // 运行时状态以控制器为准翻转；生产同步落盘偏好，preview 不写生产 UserDefaults
        let next = !(panelHoverController?.isEnabled ?? panelHoverEnabled)
        if !preview { UserDefaults.standard.set(next, forKey: GLMPanelHoverPreference.defaultsKey) }
        panelHoverController?.setEnabled(next)
    }
    private func makeUpdateConfirmation(tag: String, notes: String, width: CGFloat) -> NSView {
        let content = GLMPanelStack(); content.orientation = .vertical; content.alignment = .leading; content.spacing = 7
        func add(_ view: NSView) { content.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
        func textLabel(_ value: String, size: CGFloat, bold: Bool = false) -> NSTextField {
            let label = NSTextField(wrappingLabelWithString: value); label.font = .systemFont(ofSize: size, weight: bold ? .semibold : .regular); return label
        }
        add(textLabel("发现新版本 \(tag)", size: 13, bold: true))
        let current = textLabel("当前版本 \(BuildInfo.version)", size: 11); current.textColor = .secondaryLabelColor; add(current)
        add(textLabel("本次更新", size: 12, bold: true))
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: width - 20, height: 100))
        text.isEditable = false; text.isSelectable = true; text.drawsBackground = false
        text.font = .systemFont(ofSize: 12); text.textColor = .labelColor
        text.textContainerInset = NSSize(width: 3, height: 3); text.textContainer?.widthTracksTextView = true
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.string = UpdateCheck.displayNotes(notes)
        let scroll = NSScrollView(); scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.documentView = text
        scroll.borderType = .bezelBorder
        let measured = (text.string as NSString).boundingRect(with: NSSize(width: width - 28, height: 10000), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: NSFont.systemFont(ofSize: 12)]).height
        scroll.heightAnchor.constraint(equalToConstant: min(134, max(48, ceil(measured) + 18))).isActive = true; add(scroll)
        let notice = textLabel("安装完成后，应用将自动重启。", size: 11); notice.textColor = .secondaryLabelColor; add(notice)
        let actions = NSStackView(); actions.orientation = .horizontal; actions.alignment = .centerY; actions.spacing = 5
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal); actions.addArrangedSubview(spacer)
        actions.addArrangedSubview(NSButton(title: "取消", target: self, action: #selector(cancelUpdateConfirmation)))
        // 主操作按钮用产品绿 prominent 样式（与页脚「数据刷新」同源），在确认页里清晰可辨
        let install = GLMPanelAction(title: "下载并安装", target: self, action: #selector(confirmUpdate))
        install.isBordered = false; install.focusRingType = .default; install.wantsLayer = true
        install.layer?.cornerRadius = 6; install.prominent = true
        install.attributedTitle = NSAttributedString(string: "下载并安装", attributes: [
            .foregroundColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .black : .white },
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold)
        ])
        install.heightAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true
        actions.addArrangedSubview(install)
        add(actions)
        return content
    }
    @objc private func cancelUpdateConfirmation() { updateConfirmation = nil; buildPanel() }
    @objc private func onUpdateApp() {
        if preview && CommandLine.arguments.contains("--preview-update-notes") {
            updateConfirmation = ("v99.0.0", "## 新增\n- 面板背景可自由切换\n\n## 优化\n- 更新前可查看本次变化")
            buildPanel(); return
        }
        guard let tag = UpdateChecker.shared.targetTag else { return }
        updateConfirmation = (tag, UpdateChecker.shared.releaseNotes)
        buildPanel()
    }
    @objc private func confirmUpdate() {
        guard let confirmation = updateConfirmation else { return }
        updateConfirmation = nil
        if preview { buildPanel(); return }
        guard confirmation.tag == UpdateChecker.shared.targetTag, confirmation.notes == UpdateChecker.shared.releaseNotes, UpdateChecker.shared.available else {
            setUpdateMessage("版本信息已变化，请重新查看更新说明", dismissAfter: 8); buildPanel(); return
        }
        if Bundle.main.bundleURL.path.contains("/AppTranslocation/") {
            let alert = NSAlert(); alert.messageText = "无法原地更新"
            alert.informativeText = "GlmUsage 正在从临时位置运行，无法原地替换。请退出应用，把 GlmUsage.app 拖入「应用程序」文件夹后从那里打开。"
            alert.addButton(withTitle: "好"); alert.runModal(); buildPanel(); return
        }
        guard let script = Bundle.main.path(forResource: "update", ofType: "sh") else {
            NSWorkspace.shared.open(UpdateCheck.releasesPage); buildPanel(); return
        }
        UpdateProgressController.shared.start(script: script, tag: confirmation.tag, appPath: Bundle.main.bundleURL.path)
        buildPanel()
    }

    @objc private func onQuit() { NSApp.terminate(nil) }
}

// MARK: - 入口（支持 --once 命令行自检）

func onceMode() {
    let credential = CredStore.loadPlanCredential()
    guard let key = credential.key else {
        print("\(credential.error)；可在 ZCode 的「使用统计」查看，或通过 GLM_API_KEY 提供 API Key"); exit(1)
    }
    let group = DispatchGroup()
    // 与 App 主路径同款：网络回调来自不同线程，全部经加锁 accumulator 合并，
    // 避免 --once 里多线程直接写同一 struct（wait 超时后边写边读的撕裂窗口）
    let acc = RefreshAccumulator()
    group.enter()
    Fetcher.fetchQuota(apiKey: key, rawKey: CredStore.isSavedKeyActive) { r in
        acc.update { current in
            current.fiveHour = r.fiveHour; current.week = r.week
            current.level = r.level; current.quotaError = r.quotaError
            current.fiveHourError = r.fiveHourError; current.weekError = r.weekError
            current.fiveHourWarning = r.fiveHourWarning; current.weekWarning = r.weekWarning
        }
        group.leave()
    }
    let now = Date()
    let dayStart = Calendar.current.startOfDay(for: now)
    for (label, from) in [("today", dayStart), ("7d", now.addingTimeInterval(-7 * 86400)),
                          ("30d", now.addingTimeInterval(-30 * 86400))] {
        group.enter()
        Fetcher.fetchModelUsage(apiKey: key, from: from, to: now, includeLocal: !CredStore.isSavedKeyActive,
                                rawKey: CredStore.isSavedKeyActive, parseDaily: false) { r, _, _, err in
            if let r = r {
                acc.update { current in
                    switch label {
                    case "today": current.tokensToday = r
                    case "7d": current.tokens7d = r
                    default: current.tokens30d = r
                    }
                }
            } else { print("tokens \(label) error: \(err ?? "?")") }
            group.leave()
        }
    }
    group.enter()
    Fetcher.fetchToolUsage(apiKey: key, from: now.addingTimeInterval(-30 * 86400), to: now, rawKey: CredStore.isSavedKeyActive) { r, _ in
        if let r = r { acc.update { $0.tools30d = r } }
        group.leave()
    }
    // 重置卡（额度重置卡）+ 套餐到期：与 token 统计同批拉取（登录态 token 与连接 key 相互独立）
    let resetCredential = CredStore.loadResetCredential()
    if let (jwt, maas) = resetCredential.tokens {
        group.enter()
        Fetcher.fetchResetCards(jwt: jwt, maas: maas) { r in
            acc.update { current in
                current.resetCards = ResetCards(fiveHour: r.fiveHour, week: r.week)
                current.fiveHourCardsError = r.fiveHourError
                current.weekCardsError = r.weekError
                current.resetCardsError = [r.fiveHourError, r.weekError].compactMap { $0 }.joined(separator: "; ")
            }
            group.leave()
        }
    } else {
        acc.update { current in
            let error = resetCredential.error
            current.fiveHourCardsError = error
            current.weekCardsError = error
            current.resetCardsError = error
        }
    }
    group.enter()
    Fetcher.fetchSubscription(apiKey: key) { r, err in
        acc.update { current in
            current.subscription = r
            current.subscriptionSucceeded = err == nil
            current.subscriptionError = err
        }
        group.leave()
    }
    _ = group.wait(timeout: .now() + 25)
    let data = acc.snapshot()
    let quotaOK: Date? = (data.fiveHour != nil || data.week != nil) ? Date() : nil
    let tokensOK: Date? = (data.tokensToday != nil || data.tokens7d != nil || data.tokens30d != nil) ? Date() : nil

    func line(_ e: LimitEntry?) -> String {
        guard let e = e else { return "--" }
        var s = "remaining=\(Fmt.pctLong(e.usedRemainingRatio)) used=\(Fmt.credits(e.used))/\(Fmt.credits(e.limit))"
        s += " reset=\(e.reset.map { Fmt.dayTime($0) } ?? "未知")"
        return s
    }
    let pk = Peak.evaluate()
    print("menubar: 5H \(Fmt.pct(data.fiveHour?.usedRemainingRatio)) / 7D \(Fmt.pct(data.week?.usedRemainingRatio))")
    print("peak: \(pk.line)")
    print("level: \(data.level ?? "?")")
    print("5h  \(line(data.fiveHour))")
    print("7d  \(line(data.week))")
    for (label, s) in [("today", data.tokensToday), ("7d", data.tokens7d), ("30d", data.tokens30d)] {
        if let s = s {
            let models = s.byModel.map { "\($0.name)=\(Fmt.tokens($0.tokens))" }.joined(separator: " ")
            print("tokens \(label): total=\(Fmt.tokens(s.totalTokens)) calls=\(Fmt.count(s.totalCalls)) \(models)")
        }
    }
    if let t = data.tools30d {
        print("tools 30d: search=\(Fmt.count(t.networkSearch)) webRead=\(Fmt.count(t.webRead))")
    }
    if let c = data.resetCards {
        let f5Cards = c.fiveHour ?? []
        let weekCards = c.week ?? []
        var s = "cards: 5h x\(f5Cards.count)"
        let f5 = f5Cards.sorted().map { Fmt.fullTime.string(from: $0) }.joined(separator: ", ")
        if !f5.isEmpty { s += " [\(f5)]" }
        s += " week x\(weekCards.count)"
        let wk = weekCards.sorted().map { Fmt.fullTime.string(from: $0) }.joined(separator: ", ")
        if !wk.isEmpty { s += " [\(wk)]" }
        print(s)
    }
    if let e = data.fiveHourCardsError { print("5h cards error: \(e)") }
    if let e = data.weekCardsError { print("week cards error: \(e)") }
    if let sub = data.subscription {
        var s = "subscription: \(sub.name)"
        if let exp = sub.expireDate { s += " expire=\(Fmt.fullSec.string(from: exp))" }
        print(s)
    }
    if data.subscriptionSucceeded && data.subscription == nil { print("subscription: no valid subscription") }
    if let e = data.subscriptionError { print("subscription error: \(e)") }
    if let e = data.fiveHourError { print("5h quota: \(e)") }
    if let e = data.weekError { print("7d quota: \(e)") }
    if let w = data.fiveHourWarning { print("5h quota warning: \(w)") }
    if let w = data.weekWarning { print("7d quota warning: \(w)") }
    if let e = data.quotaError { print("quota error: \(e)") }
    print("lastOK: quota=\(Fmt.lastOK(quotaOK)) tokens=\(Fmt.lastOK(tokensOK))")
    exit(0)
}

enum GLMHistoryAdapter {
    static func operationResult(_ outcome: ResetUseOutcome) -> GLMQuotaOperationResult {
        outcome.used ? .confirmedUsed : (outcome.retryable ? .unknown : .rejected)
    }
    static func observation(_ fresh: UsageData, requestStartedAt: Date, observedAt: Date) -> GLMQuotaObservation? {
        guard fresh.weekError == nil, fresh.weekWarning == nil, let week = fresh.week, let reset = week.reset else { return nil }
        let observation = GLMQuotaObservation(requestStartedAt: requestStartedAt, observedAt: observedAt,
            limitCredits: week.limit, reportedUsedCredits: week.used, remainingCredits: week.remaining,
            resetAt: reset, planLevel: fresh.level)
        return observation.isValid ? observation : nil
    }
}

enum GLMOfflineRegression {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw Failure(description: message) }
    }

    static func run() -> Int32 {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GlmUsage-self-test-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let now = Date(timeIntervalSince1970: 1_800_000_000)

            try expect(GLMHistoryAdapter.operationResult(.init(used: true, error: nil, retryable: false)) == .confirmedUsed &&
                       GLMHistoryAdapter.operationResult(.init(used: false, error: nil, retryable: true)) == .unknown &&
                       GLMHistoryAdapter.operationResult(.init(used: false, error: nil, retryable: false)) == .rejected,
                       "reset evidence mapping must preserve existing protocol")
            let typedFixture = CredStore.resolvePlanCredentialTyped(envValue: "fixture-key", record: [:])
            try expect(typedFixture.key == "fixture-key" && typedFixture.mode == .apiKey,
                       "environment credential must be an API Key")
            let fakeWeek = LimitEntry(label: "7D", isFiveHour: false, limit: 10000, used: 4300,
                                      remaining: 5700, usedRatio: 0.43, reset: now.addingTimeInterval(1000))
            var historyFresh = UsageData()
            try expect(GLMHistoryAdapter.observation(historyFresh, requestStartedAt: now, observedAt: now) == nil,
                       "missing fresh week must not sample")
            historyFresh.week = fakeWeek; historyFresh.weekWarning = "fixture warning"
            try expect(GLMHistoryAdapter.observation(historyFresh, requestStartedAt: now, observedAt: now) == nil,
                       "warning week must not sample")
            historyFresh.weekWarning = nil
            try expect(GLMHistoryAdapter.observation(historyFresh, requestStartedAt: now, observedAt: now)?.remainingCredits == 5700,
                       "valid week not captured")

            let heartbeatDelivery = DispatchQueue(label: "GlmUsage.self-test.history-delivery")
            var heartbeatSnapshots: [GLMQuotaCycleSnapshot] = []
            var heartbeatWrites = 0
            let heartbeatCoordinator = GLMQuotaCycleCoordinator(
                root: root.appendingPathComponent("history-heartbeat"),
                writer: { _, _ in heartbeatWrites += 1 }, deliveryQueue: heartbeatDelivery,
                deliver: { heartbeatSnapshots.append($0) })
            heartbeatCoordinator.activate(.apiKey("fixture-heartbeat"))
            func observeHeartbeat(_ seconds: Double, resetJitter: Double = 0) {
                let time = now.addingTimeInterval(seconds)
                let observation = GLMQuotaObservation(requestStartedAt: time.addingTimeInterval(-1),
                    observedAt: time, limitCredits: 10000, reportedUsedCredits: 4300,
                    remainingCredits: 5700, resetAt: now.addingTimeInterval(604800 + resetJitter), planLevel: "PRO")
                let token = heartbeatCoordinator.capture(requestStartedAt: observation.requestStartedAt)!
                heartbeatCoordinator.observe(observation, token: token)
                heartbeatCoordinator.drain(); heartbeatDelivery.sync {}
            }
            observeHeartbeat(0)
            observeHeartbeat(10, resetJitter: 1)
            try expect(heartbeatWrites == 1, "reset jitter alone must not force history writes")
            observeHeartbeat(300)
            let lastHeartbeat = heartbeatDelivery.sync { heartbeatSnapshots.last?.state.current?.lastObservation.observedAt }
            try expect(heartbeatWrites == 2 && lastHeartbeat == now.addingTimeInterval(300),
                       "unchanged quota heartbeat must update the UI observation timestamp")

            let recoveryCases: [(String?, String?, GLMConnectionRecovery.Action)] = [
                (nil, nil, .none), ("HTTP 500", nil, .none), ("request timed out", nil, .none),
                (CredStore.keychainUnavailableMessage, nil, .unlock),
                (CredStore.v2LockedMessage, nil, .unlock), (nil, CredStore.v2LockedMessage, .unlock),
                (CredStore.missingPlanMessage, nil, .settings), (CredStore.newCredentialMessage, nil, .settings),
                ("HTTP 401", nil, .settings), ("HTTP 403", nil, .settings)]
            for (quota, reset, action) in recoveryCases {
                try expect(GLMConnectionRecovery.action(quotaError: quota, resetError: reset) == action,
                           "connection recovery route must distinguish authorization from transient failures")
            }

            try expect(GLMNumber.finite(nil) == nil, "missing numeric value became zero")
            try expect(GLMNumber.finite(true) == nil, "boolean numeric value was accepted")
            try expect(GLMNumber.finite(Double.nan) == nil && GLMNumber.finite(Double.infinity) == nil,
                       "non-finite numeric value was accepted")
            try expect(GLMNumber.integer(2.5) == nil && GLMNumber.integer("9223372036854775808") == nil,
                       "fractional or out-of-range integer was accepted")

            let quotaFixture: [String: Any] = ["level": "pro", "limits": [
                ["type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 100,
                 "currentValue": "NaN", "remaining": 50, "percentage": 50],
                ["type": "CREDIT_LIMIT", "unit": 6, "number": 7, "usage": 400,
                 "currentValue": 100, "remaining": 300, "percentage": 25,
                 "nextResetTime": now.addingTimeInterval(3_600).timeIntervalSince1970 * 1000]
            ]]
            let fixtureURL = root.appendingPathComponent("quota.json")
            try JSONSerialization.data(withJSONObject: quotaFixture).write(to: fixtureURL)
            let decoded = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as! [String: Any]
            let partial = Fetcher.parseQuota(decoded, error: nil, now: now)
            try expect(partial.fiveHour == nil && partial.fiveHourError != nil,
                       "invalid 5H quota was not rejected")
            try expect(partial.week?.used == 100 && partial.weekError == nil,
                       "valid 7D quota was discarded with invalid 5H")
            // 超额用尽（currentValue > usage）是服务端合法状态：应保留窗口并显示 100% 已用
            // （周窗 number==1 是真实接口实测值，见下方 roundedQuotaJSON 注释）
            let overUsed = Fetcher.parseQuota(["limits": [
                ["type": "CREDIT_LIMIT", "unit": 6, "number": 1, "usage": 60_000,
                 "currentValue": 60_004, "remaining": 0, "percentage": 100]
            ]], error: nil, now: now)
            try expect(overUsed.week?.usedRatio == 1 && overUsed.week?.remaining == 0
                       && overUsed.weekError == nil,
                       "over-quota (currentValue > usage) window was rejected")

            let badReset = Fetcher.parseQuota(["limits": [
                ["type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 100,
                 "currentValue": 20, "remaining": 80, "percentage": 20, "nextResetTime": "bad"],
                ["type": "CREDIT_LIMIT", "unit": 6, "number": 7, "usage": 400,
                 "currentValue": 100, "remaining": 300, "percentage": 25]
            ]], error: nil, now: now)
            try expect(badReset.fiveHour?.remaining == 80 && badReset.fiveHour?.reset == nil
                       && (badReset.fiveHourWarning?.contains("nextResetTime") ?? false)
                       && badReset.fiveHourError == nil && badReset.weekError == nil && badReset.weekWarning == nil, "bad reset suppressed quota or contaminated other window")
            let warningFresh = GLMFreshness.apply(fresh: badReset.fiveHour, failure: badReset.fiveHourError,
                old: nil, oldLastOK: nil, oldError: "previous failure", now: now)
            try expect(warningFresh.value != nil && warningFresh.lastOK == now && warningFresh.error == nil,
                       "valid quota with reset warning was treated as a failed refresh")
            // 2026-11-04 实际接口的脱敏额度字段：两窗口均有效，不应出现橙色异常提示。
            let roundedQuotaJSON = """
            {"limits":[
              {"type":"CREDIT_LIMIT","unit":3,"number":5,"usage":2000,
               "currentValue":0,"remaining":1999,"percentage":1},
              {"type":"CREDIT_LIMIT","unit":6,"number":1,"usage":10000,
               "currentValue":2961,"remaining":7038,"percentage":29}
            ]}
            """
            let roundedQuota = try JSONSerialization.jsonObject(with: Data(roundedQuotaJSON.utf8)) as! [String: Any]
            let rounded = Fetcher.parseQuota(roundedQuota, error: nil, now: now)
            try expect(rounded.fiveHour?.remaining == 1999 && rounded.week?.remaining == 7038
                       && rounded.fiveHourWarning == nil && rounded.weekWarning == nil
                       && rounded.fiveHourError == nil && rounded.weekError == nil,
                       "server-rounded 5H/7D quota fields caused false warnings")
            try expect(abs((rounded.fiveHour?.usedRemainingRatio ?? -1) - 0.9995) < 0.000001
                       && abs((rounded.week?.usedRemainingRatio ?? -1) - 0.7038) < 0.000001,
                       "rounded quota did not preserve remaining-credit progress")
            for (remaining, percentage, warned) in [(80.0, 20.0, false), (79.0, 20.4, false),
                                                      (80.0, 19.0, false), (80.0, 21.0, false),
                                                      (80.0, 18.99, true), (80.0, 21.01, true),
                                                      (10.0, 20.0, true), (80.0, 80.0, true)] {
                let value = Fetcher.parseQuota(["limits": [["type": "CREDIT_LIMIT", "unit": 3, "number": 5,
                    "usage": 100, "currentValue": 20, "remaining": remaining, "percentage": percentage]]], error: nil, now: now)
                let ratioMatches = value.fiveHour.map { abs($0.usedRemainingRatio - remaining / 100) < 0.000001 } ?? false
                let hasWarning = value.fiveHourWarning?.contains("inconsistent") ?? false
                try expect(ratioMatches && value.fiveHourError == nil && hasWarning == warned,
                           "quota rounding tolerance hid an inconsistency or raised a false warning")
            }
            let reverse = Fetcher.parseQuota(["limits": [
                ["type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 100,
                 "currentValue": 0, "remaining": 100, "percentage": 0],
                ["type": "CREDIT_LIMIT", "unit": 6, "number": 7, "usage": 400,
                 "currentValue": 10, "remaining": 390, "percentage": true]
            ]], error: nil, now: now)
            try expect(reverse.fiveHour?.usedRatio == 0, "valid zero-use quota was rejected")
            try expect(reverse.week == nil && reverse.weekError != nil,
                       "invalid percentage was treated as zero")
            let missing = Fetcher.parseQuota([:], error: nil, now: now)
            try expect(missing.fiveHour == nil && missing.week == nil
                       && missing.fiveHourError != nil && missing.weekError != nil,
                       "missing quota windows were reported as success")
            for field in ["usage", "currentValue", "remaining"] {
                var row: [String: Any] = ["type": "CREDIT_LIMIT", "unit": 3, "number": 5,
                    "usage": 100, "currentValue": 20, "remaining": 80, "percentage": 20]
                row[field] = 1e100
                let oversized = Fetcher.parseQuota(["limits": [row]], error: nil, now: now)
                try expect(oversized.fiveHour == nil && oversized.fiveHourError != nil,
                           "oversized quota \(field) was accepted")
            }
            try expect(Fmt.credits(1e100) == "超出范围"
                       && Fmt.credits(Double(Int.max)) == "超出范围"
                       && Fmt.credits(1234) != "超出范围"
                       && Fmt.count(1e100) == "超出范围",
                       "credit/count formatting overflowed or changed normal values")

            try expect(Fetcher.parseModelUsage(["totalUsage": ["totalTokensUsage": 0,
                "totalModelCallCount": 0]])?.totalTokens == 0,
                "valid zero model usage was rejected")
            try expect(Fetcher.parseModelUsage(["totalUsage": ["totalTokensUsage": true,
                "totalModelCallCount": 2]]) == nil, "invalid model token count became zero")
            try expect(Fetcher.parseModelUsage(["totalUsage": ["totalTokensUsage": 10]]) == nil,
                       "missing model call count became zero")
            for count: Any in [1e100, Double(Int.max), 1.5] {
                try expect(Fetcher.parseModelUsage(["totalUsage": ["totalTokensUsage": 10,
                    "totalModelCallCount": count]]) == nil,
                    "oversized or fractional model call count was accepted")
            }
            try expect(Fetcher.parseModelUsage(["totalUsage": ["totalTokensUsage": 10,
                "totalModelCallCount": 3]])?.totalCalls == 3,
                "valid model call count changed")
            // 重名模型行 = 协议异常：与 parseTimeline 同口径整体拒绝，不双计展示
            try expect(Fetcher.parseModelUsage([
                "totalUsage": ["totalTokensUsage": 10, "totalModelCallCount": 3],
                "modelSummaryList": [["modelName": "glm-a", "totalTokens": 5],
                                     ["modelName": "glm-a", "totalTokens": 7]]
            ]) == nil, "duplicate model rows were accepted in modelSummaryList")

            // 临时 SQLite 覆盖真实读取 → 周期总量/模型合并 → 日图的整条补统计路径。
            let startPlanPath = root.appendingPathComponent("zcode.sqlite").path
            var fixtureDB: OpaquePointer?
            try expect(sqlite3_open(startPlanPath, &fixtureDB) == SQLITE_OK, "cannot create usage fixture")
            defer { sqlite3_close(fixtureDB) }
            let calendar = Calendar.current
            let todayStart = calendar.startOfDay(for: now)
            let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart)!
            let sevenStart = now.addingTimeInterval(-7 * 86_400)
            let thirtyStart = now.addingTimeInterval(-30 * 86_400)
            func insertUsage(_ id: Int, _ date: Date, _ provider: String, _ model: String,
                             _ status: String, _ reported: String, _ computed: Int) throws {
                let sql = """
                    INSERT INTO model_usage VALUES (\(id), \(Int64(date.timeIntervalSince1970 * 1_000)),
                    '\(provider)', '\(model)', '\(status)', \(reported), \(computed));
                    """
                try expect(sqlite3_exec(fixtureDB, sql, nil, nil, nil) == SQLITE_OK, "cannot insert usage fixture")
            }
            try expect(sqlite3_exec(fixtureDB, """
                CREATE TABLE model_usage (id INTEGER PRIMARY KEY, started_at INTEGER, provider_id TEXT,
                    model_id TEXT, status TEXT, provider_total_tokens INTEGER, computed_total_tokens INTEGER);
                """, nil, nil, nil) == SQLITE_OK, "cannot create usage table")
            try insertUsage(1, todayStart, "account:bigmodel-start-plan", "glm-5.3-flash", "completed", "100", 900)
            try insertUsage(2, now, "builtin:bigmodel-start-plan", "GLM-5.3-Flash", "error", "NULL", 40)
            try insertUsage(3, yesterdayStart, "account:bigmodel-start-plan", "GLM-5.3-Flash", "completed", "200", 200)
            try insertUsage(4, sevenStart.addingTimeInterval(-1), "account:bigmodel-start-plan", "GLM-5.3", "completed", "300", 300)
            try insertUsage(5, thirtyStart.addingTimeInterval(-1), "account:bigmodel-start-plan", "GLM-5.3", "completed", "400", 400)
            try insertUsage(6, now, "account:bigmodel-individual-coding-plan", "GLM-5.3-Flash", "completed", "9999", 9999)
            try insertUsage(7, now, "account:zai-start-plan", "GLM-5.3-Flash", "completed", "9999", 9999)
            try insertUsage(8, now, "account:bigmodel-start-plan", "GLM-5.3-Flash", "running", "9999", 9999)
            try insertUsage(9, now, "account:bigmodel-start-plan", "GLM-5.3-Flash", "cancelled", "NULL", 0)
            try insertUsage(10, now.addingTimeInterval(1), "account:bigmodel-start-plan", "GLM-5.3-Flash", "completed", "9999", 9999)
            let startPlan = try GLMStartPlanUsage.load(from: thirtyStart, to: now, databasePath: startPlanPath)
            let officialUsage = ModelUsage(totalTokens: 10, totalCalls: 1, byModel: [("GLM-5.3-Flash", 10)])
            let mergedToday = startPlan.merging(officialUsage, from: todayStart, to: now)
            try expect(mergedToday.totalTokens == 150 && mergedToday.totalCalls == 3
                       && mergedToday.byModel.count == 1 && mergedToday.byModel[0].name == "GLM-5.3-Flash"
                       && mergedToday.byModel[0].tokens == 150,
                       "Start Plan today/provider filtering/cache accounting/model merge changed")
            let mergedSeven = startPlan.merging(officialUsage, from: sevenStart, to: now)
            let mergedThirty = startPlan.merging(officialUsage, from: thirtyStart, to: now)
            try expect(mergedSeven.totalTokens == 350 && mergedSeven.totalCalls == 4
                       && mergedThirty.totalTokens == 650 && mergedThirty.totalCalls == 5,
                       "Start Plan rolling window boundaries changed")
            try expect(startPlan.merging(officialUsage, from: todayStart, to: now).totalTokens == 150,
                       "refresh counted Start Plan more than once")
            let mergedDays = startPlan.merging([GLMDayBucket(day: yesterdayStart, tokens: 20),
                                                GLMDayBucket(day: todayStart, tokens: nil)])
            try expect(mergedDays[0].tokens == 220 && mergedDays[1].tokens == nil,
                       "Start Plan daily merge lost a day or fabricated complete missing data")
            let oldestDay = calendar.startOfDay(for: thirtyStart)
            try expect(startPlan.merging([GLMDayBucket(day: oldestDay, tokens: 0)])[0].tokens == 400,
                       "Start Plan day chart lost the partial rolling window's full natural day")
            let missingStartPlan = try GLMStartPlanUsage.load(from: thirtyStart, to: now,
                databasePath: root.appendingPathComponent("missing.sqlite").path)
            try expect(missingStartPlan.records.isEmpty, "missing optional ZCode database was rejected")
            try expect(sqlite3_exec(fixtureDB, "DROP TABLE model_usage", nil, nil, nil) == SQLITE_OK,
                       "cannot prepare older ZCode fixture")
            let olderStartPlan = try GLMStartPlanUsage.load(from: thirtyStart, to: now, databasePath: startPlanPath)
            try expect(olderStartPlan.records.isEmpty, "older ZCode broke existing server usage")
            try expect(sqlite3_exec(fixtureDB, "CREATE TABLE model_usage (unrecognized TEXT)", nil, nil, nil) == SQLITE_OK,
                       "cannot prepare incompatible ZCode fixture")
            var rejectedStartPlanSchema = false
            do { _ = try GLMStartPlanUsage.load(from: thirtyStart, to: now, databasePath: startPlanPath) }
            catch { rejectedStartPlanSchema = true }
            try expect(rejectedStartPlanSchema, "unreadable Start Plan silently became zero")

            // ---- 本机模型速度/缓存命中（GLMLocalModelStats）：计划口径 11 项回归，fixture 全在临时目录 ----
            // 数据事实与口径见 GLMLocalModelStats 头注（docs/plans/2026-11-15-speed-cache-cards.md）。
            // 11 项断言对照：
            //  1 加权 decode tps 精确（毫秒→秒换算）          6 命中率加权精确（Σcache_read/Σinput）
            //  2 cancelled/running 行不进样本与分母           7 input≤0 行不进分母（含 cache_read>0 的负 input 行）
            //  3 first_token NULL 行只计请求数               8 无缓存活动 → nil（—）而非 0%；全窗无活动 → 整体也 nil
            //  4 completed≤first 行剔除、不产生除零          9 缺 cache 列 → 抛错；缺表/缺库 → 空快照
            //  5 大小写模型合并、显示名保留首现              10 毫秒时间戳与 startOfDay 日界、周期外行不进统计
            //  11 单连接批量读三周期与逐周期独立 load 逐字节一致（口径红线）
            let statsPath = root.appendingPathComponent("local-stats.sqlite").path
            var statsFixtureDB: OpaquePointer?
            try expect(sqlite3_open(statsPath, &statsFixtureDB) == SQLITE_OK, "cannot create local stats fixture")
            defer { sqlite3_close(statsFixtureDB) }
            try expect(sqlite3_exec(statsFixtureDB, """
                CREATE TABLE model_usage (id INTEGER PRIMARY KEY, started_at INTEGER, model_id TEXT, status TEXT,
                    cancelled_by_user INTEGER, output_tokens INTEGER, first_token_at INTEGER, completed_at INTEGER,
                    time_to_first_token_ms INTEGER, input_tokens INTEGER,
                    cache_read_input_tokens INTEGER, cache_creation_input_tokens INTEGER);
                """, nil, nil, nil) == SQLITE_OK, "cannot create local stats table")
            func insertStats(_ id: Int, _ startedAt: Date, _ model: String, _ status: String, _ cancelled: Int,
                             _ output: Int, _ firstToken: Date?, _ completed: Date?, _ ttft: Int?,
                             _ input: Int, _ cacheRead: Int, _ cacheCreation: Int) throws {
                func ms(_ date: Date?) -> String { date.map { String(Int64($0.timeIntervalSince1970 * 1000)) } ?? "NULL" }
                let sql = """
                    INSERT INTO model_usage VALUES (\(id), \(Int64(startedAt.timeIntervalSince1970 * 1000)),
                        '\(model)', '\(status)', \(cancelled), \(output), \(ms(firstToken)), \(ms(completed)),
                        \(ttft.map(String.init) ?? "NULL"), \(input), \(cacheRead), \(cacheCreation));
                    """
                try expect(sqlite3_exec(statsFixtureDB, sql, nil, nil, nil) == SQLITE_OK,
                           "cannot insert local stats row \(id)")
            }
            // 全部行落在今天自然日内（相对 todayStart 秒级偏移），保证与机器时区无关
            let statsT0 = todayStart.addingTimeInterval(60)
            // 1：speed-a 两行 1000tok/10000ms + 640tok/6000ms → 1000×1640/16000 = 102.5（单请求平均同为 90/102.5 混淆，用 5 继续区分）
            try insertStats(1, statsT0, "speed-a", "completed", 0, 1000, statsT0, statsT0.addingTimeInterval(10), 2300, 400, 384, 0)
            try insertStats(2, statsT0.addingTimeInterval(10), "speed-a", "completed", 0, 640, statsT0, statsT0.addingTimeInterval(6), 3900, 160, 0, 0)
            // 5：GLM-5.3（首现）+ glm-5.3 合并；1000tok/10s 与 480tok/6s → 加权 92.5 ≠ 单请求平均 90
            try insertStats(3, statsT0.addingTimeInterval(20), "GLM-5.3", "completed", 0, 1000, statsT0, statsT0.addingTimeInterval(10), 2300, 400, 384, 0)
            try insertStats(4, statsT0.addingTimeInterval(30), "glm-5.3", "completed", 0, 480, statsT0, statsT0.addingTimeInterval(6), 500, 60, 0, 0)
            // 2：cancelled_by_user=1 与 status='running' 行（999/888 不得进任何合计）
            try insertStats(5, statsT0.addingTimeInterval(40), "GLM-5.3", "completed", 1, 999, statsT0, statsT0.addingTimeInterval(1), 100, 999, 999, 0)
            try insertStats(6, statsT0.addingTimeInterval(50), "GLM-5.3", "running", 0, 888, statsT0, statsT0.addingTimeInterval(1), 100, 888, 0, 0)
            // 3：first_token NULL 只计请求；4：completed==first 与 completed<first 剔除（ttft 0/负值也不进均值）
            try insertStats(7, statsT0.addingTimeInterval(60), "k3.1-pro", "completed", 0, 200, nil, nil, nil, 100, 0, 0)
            try insertStats(8, statsT0.addingTimeInterval(70), "k3.1-pro", "completed", 0, 300, statsT0, statsT0, 0, 0, 0, 0)
            try insertStats(9, statsT0.addingTimeInterval(80), "k3.1-pro", "completed", 0, 50, statsT0.addingTimeInterval(2), statsT0.addingTimeInterval(1), -5, 0, 0, 0)
            // 6/7：claude 命中率 760/1000=0.76；input=0 与 input=-5（带 cache_read 44）的行不进分母/分子
            try insertStats(10, statsT0.addingTimeInterval(90), "claude-sonnet-5-5", "completed", 0, 800, statsT0, statsT0.addingTimeInterval(8), 6400, 1000, 760, 40)
            try insertStats(11, statsT0.addingTimeInterval(100), "claude-sonnet-5-5", "completed", 0, 10, statsT0, statsT0.addingTimeInterval(0.1), 10, 0, 0, 0)
            try insertStats(12, statsT0.addingTimeInterval(110), "claude-sonnet-5-5", "completed", 0, 0, nil, nil, nil, -5, 44, 0)
            // 8：deepseek 整窗无缓存活动 → 命中率 nil；creation-only 模型是真实 0%（与 — 严格区分）
            try insertStats(13, statsT0.addingTimeInterval(120), "deepseek-flash", "completed", 0, 0, nil, nil, nil, 284_000, 0, 0)
            try insertStats(14, statsT0.addingTimeInterval(130), "creation-only", "completed", 0, 0, nil, nil, nil, 70, 0, 15)
            // 10：todayStart 整点行准入、todayStart−1ms 行只进滚动 7 天窗；now 整点行准入（to 边界含端点）
            try insertStats(15, todayStart, "boundary-model", "completed", 0, 10, todayStart, todayStart.addingTimeInterval(1), 100, 20, 0, 0)
            try insertStats(16, todayStart.addingTimeInterval(-0.001), "boundary-model", "completed", 0, 20,
                            todayStart.addingTimeInterval(-1), todayStart.addingTimeInterval(-0.5), 200, 30, 0, 0)
            try insertStats(17, now, "GLM-5.3", "completed", 0, 0, nil, nil, nil, 0, 0, 0)

            let todayStats = try GLMLocalModelStats.load(from: todayStart, to: now, databasePath: statsPath, calendar: calendar)
            try expect(todayStats.rows.count == 7, "local stats model grouping changed")
            let speedA = todayStats.rows.first { $0.name == "speed-a" }
            // 1. 已知两组行 → decode tps 精确等于 1000×1640/16000 = 102.5（毫秒→秒换算正确），TTFT 均值 3100ms
            try expect(speedA?.requests == 2 && speedA?.decodeSamples == 2 && speedA?.decodeTps == 102.5
                       && speedA?.avgTtftMs == 3100,
                       "local stats weighted decode tps/ttft changed")
            let glmMerged = todayStats.rows.first { $0.name == "GLM-5.3" }
            // 2. cancelled_by_user=1 与 running 行不进样本与分母（999/888 未计入任何合计）
            // 5. GLM-5.3 与 glm-5.3 合并一组，显示名保留先出现者；加权 1000×1480/16000 = 92.5 ≠ 平均 90
            try expect(glmMerged?.name == "GLM-5.3" && glmMerged?.requests == 3 && glmMerged?.decodeSamples == 2
                       && glmMerged?.decodeTps == 92.5 && glmMerged?.avgTtftMs == 1400
                       && glmMerged?.inputTokens == 460 && glmMerged?.cacheReadTokens == 384,
                       "cancelled/running rows leaked into local stats or the case-insensitive model merge broke")
            let k3 = todayStats.rows.first { $0.name == "k3.1-pro" }
            // 3/4. first_token NULL 行只计请求数不进样本；completed≤first 行被剔除，不产生除零（tps/ttft 均 nil）
            try expect(k3?.requests == 3 && k3?.decodeSamples == 0 && k3?.decodeTps == nil
                       && k3?.avgTtftMs == nil && k3?.outputTokens == 550,
                       "first_token NULL or completed<=first rows broke the sample guards")
            let claude = todayStats.rows.first { $0.name == "claude-sonnet-5-5" }
            // 6. 加权命中率精确 = 760/1000；7. input=0 与 input=-5 行不进任何分母/分子
            try expect(claude?.requests == 3 && claude?.decodeTps == 100 && claude?.avgTtftMs == 3205
                       && claude?.inputTokens == 1000 && claude?.cacheReadTokens == 760
                       && claude?.cacheHitRate == 0.76,
                       "cache hit rate weighting or the input<=0 denominator guard changed")
            let deepseek = todayStats.rows.first { $0.name == "deepseek-flash" }
            // 8a. 整窗无任何 cache_read>0/cache_creation>0 → 命中率 nil（显示 —），不是 0%
            try expect(deepseek?.cacheHitRate == nil && deepseek?.inputTokens == 284_000,
                       "cache-free model must keep hit rate nil (—), not 0%")
            let creationOnly = todayStats.rows.first { $0.name == "creation-only" }
            // 8b. 仅有 cache_creation>0 的模型有缓存活动 → 真实 0%，与 — 严格区分
            try expect(creationOnly?.cacheHitRate == 0.0 && creationOnly?.inputTokens == 70,
                       "creation-only cache activity must be a real 0%, distinct from —")
            let boundaryToday = todayStats.rows.first { $0.name == "boundary-model" }
            // 10a. todayStart 整点行（from 边界含端点）准入；todayStart−1ms 行不进今天窗口
            try expect(boundaryToday?.requests == 1 && boundaryToday?.decodeSamples == 1
                       && boundaryToday?.decodeTps == 10,
                       "millisecond day boundary or window filtering changed")
            // 整体行 = 全模型合计比值（加权，非平均）：1528/286210
            try expect(todayStats.overall?.requests == 14 && todayStats.overall?.inputTokens == 286_210
                       && todayStats.overall?.cacheReadTokens == 1528
                       && todayStats.overall?.cacheHitRate == 1528.0 / 286_210.0,
                       "overall cache hit rate must be the all-model weighted ratio")
            let sevenStats = try GLMLocalModelStats.load(from: now.addingTimeInterval(-7 * 86_400), to: now,
                                                         databasePath: statsPath, calendar: calendar)
            let boundarySeven = sevenStats.rows.first { $0.name == "boundary-model" }
            // 10b. 滚动 7 天窗含昨日尾行（todayStart−1ms）：两行 30tok/1500ms → 20.0，TTFT 均值 150ms
            try expect(boundarySeven?.requests == 2 && boundarySeven?.decodeSamples == 2
                       && boundarySeven?.decodeTps == 20 && boundarySeven?.avgTtftMs == 150,
                       "rolling 7-day window lost the previous day's tail")
            // 11. 单次 SQL 扫描批量读三周期（生产 refreshLocalModelStats 路径）：与逐周期独立 load
            //     逐字节一致（同库同查询同累计，口径红线）
            let batchedStats = try GLMLocalModelStats.loadAll(now: now, databasePath: statsPath, calendar: calendar)
            let thirtyStats = try GLMLocalModelStats.load(from: now.addingTimeInterval(-30 * 86_400), to: now,
                                                          databasePath: statsPath, calendar: calendar)
            try expect(batchedStats.count == 3 && batchedStats[.today] == todayStats
                       && batchedStats[.sevenDays] == sevenStats && batchedStats[.thirtyDays] == thirtyStats,
                       "single-connection batched stats must match per-period loads byte for byte")
            // 11b. 跨周期大小写首现不同 + 边界时间戳精确匹配（独立 fixture，证明三累加器互不污染 order/displayName）
            let multiPeriodPath = root.appendingPathComponent("local-stats-multi-period.sqlite").path
            var multiPeriodDB: OpaquePointer?
            try expect(sqlite3_open(multiPeriodPath, &multiPeriodDB) == SQLITE_OK, "cannot create multi-period stats fixture")
            defer { sqlite3_close(multiPeriodDB) }
            try expect(sqlite3_exec(multiPeriodDB, """
                CREATE TABLE model_usage (id INTEGER PRIMARY KEY, started_at INTEGER, model_id TEXT, status TEXT,
                    cancelled_by_user INTEGER, output_tokens INTEGER, first_token_at INTEGER, completed_at INTEGER,
                    time_to_first_token_ms INTEGER, input_tokens INTEGER,
                    cache_read_input_tokens INTEGER, cache_creation_input_tokens INTEGER);
                """, nil, nil, nil) == SQLITE_OK, "cannot create multi-period stats table")
            func insertMulti(_ id: Int, _ startedAt: Date, _ model: String, _ output: Int, _ input: Int) throws {
                let ts = Int64(startedAt.timeIntervalSince1970 * 1000)
                let sql = """
                    INSERT INTO model_usage VALUES (\(id), \(ts), '\(model)', 'completed', 0, \(output),
                        \(ts), \(ts + 1000), 500, \(input), \(input / 2), 0);
                    """
                try expect(sqlite3_exec(multiPeriodDB, sql, nil, nil, nil) == SQLITE_OK, "cannot insert multi-period row \(id)")
            }
            let sevenStartDay = calendar.startOfDay(for: GLMLocalModelStats.Period.sevenDays.windowStart(now: now, calendar: calendar))
            let thirtyStartDay = calendar.startOfDay(for: GLMLocalModelStats.Period.thirtyDays.windowStart(now: now, calendar: calendar))
            // 30d 边界外（-1ms）与边界整点（首现 lowercase "glm-5"）
            try insertMulti(1, thirtyStartDay.addingTimeInterval(-0.001), "out-of-window", 50, 100)
            try insertMulti(2, thirtyStartDay, "glm-5", 100, 200)
            // 7d 边界外（-1ms，仅进 30d）与边界整点（7d 首现 Title Case "Glm-5"）
            try insertMulti(3, sevenStartDay.addingTimeInterval(-0.001), "edge-30d-only", 60, 120)
            try insertMulti(4, sevenStartDay, "Glm-5", 200, 400)
            // today 边界外（-1ms，进 7d/30d）与边界整点（today 首现 UPPER "GLM-5"）
            try insertMulti(5, todayStart.addingTimeInterval(-0.001), "edge-7d-only", 70, 140)
            try insertMulti(6, todayStart, "GLM-5", 300, 600)
            let multiBatch = try GLMLocalModelStats.loadAll(now: now, databasePath: multiPeriodPath, calendar: calendar)
            let multiToday = try GLMLocalModelStats.load(from: GLMLocalModelStats.Period.today.windowStart(now: now, calendar: calendar), to: now, databasePath: multiPeriodPath, calendar: calendar)
            let multiSeven = try GLMLocalModelStats.load(from: GLMLocalModelStats.Period.sevenDays.windowStart(now: now, calendar: calendar), to: now, databasePath: multiPeriodPath, calendar: calendar)
            let multiThirty = try GLMLocalModelStats.load(from: GLMLocalModelStats.Period.thirtyDays.windowStart(now: now, calendar: calendar), to: now, databasePath: multiPeriodPath, calendar: calendar)
            try expect(multiBatch[.today] == multiToday
                       && multiBatch[.sevenDays] == multiSeven
                       && multiBatch[.thirtyDays] == multiThirty,
                       "single-scan loadAll diverged from independent load on cross-period case/boundary fixture")
            try expect(multiBatch[.thirtyDays]?.rows.first(where: { $0.name.lowercased() == "glm-5" })?.name == "glm-5"
                       && multiBatch[.sevenDays]?.rows.first(where: { $0.name.lowercased() == "glm-5" })?.name == "Glm-5"
                       && multiBatch[.today]?.rows.first(where: { $0.name.lowercased() == "glm-5" })?.name == "GLM-5",
                       "each period must preserve its own first-seen model displayName casing")
            try expect(multiBatch[.thirtyDays]?.rows.contains(where: { $0.name == "out-of-window" }) == false
                       && multiBatch[.sevenDays]?.rows.contains(where: { $0.name == "edge-30d-only" }) == false
                       && multiBatch[.today]?.rows.contains(where: { $0.name == "edge-7d-only" }) == false,
                       "period lower-bound timestamps leaked across windows")
            // 8c. 全部模型无缓存活动 → 整体行命中率也为 nil（独立 fixture 库）
            let overallNilPath = root.appendingPathComponent("local-stats-overall-nil.sqlite").path
            var overallNilDB: OpaquePointer?
            try expect(sqlite3_open(overallNilPath, &overallNilDB) == SQLITE_OK, "cannot create overall-nil fixture")
            defer { sqlite3_close(overallNilDB) }
            let overallNilMs = Int64(todayStart.timeIntervalSince1970 * 1000)
            try expect(sqlite3_exec(overallNilDB, """
                CREATE TABLE model_usage (id INTEGER PRIMARY KEY, started_at INTEGER, model_id TEXT, status TEXT,
                    cancelled_by_user INTEGER, output_tokens INTEGER, first_token_at INTEGER, completed_at INTEGER,
                    time_to_first_token_ms INTEGER, input_tokens INTEGER,
                    cache_read_input_tokens INTEGER, cache_creation_input_tokens INTEGER);
                INSERT INTO model_usage VALUES (1, \(overallNilMs), 'm-x', 'completed', 0, 0, NULL, NULL, NULL, 80, 0, 0),
                                               (2, \(overallNilMs), 'm-y', 'completed', 0, 0, NULL, NULL, NULL, 40, 0, 0);
                """, nil, nil, nil) == SQLITE_OK, "cannot seed overall-nil fixture")
            let overallNilStats = try GLMLocalModelStats.load(from: todayStart, to: now, databasePath: overallNilPath, calendar: calendar)
            try expect(overallNilStats.rows.allSatisfy { $0.cacheHitRate == nil }
                       && overallNilStats.overall?.cacheHitRate == nil
                       && overallNilStats.overall?.inputTokens == 120,
                       "a cache-free window must keep the overall hit rate nil")
            // 9. 缺 cache 列的 fixture → 抛错（不静默置零）；缺表/缺库 → 空快照
            try expect(sqlite3_exec(statsFixtureDB, "DROP TABLE model_usage", nil, nil, nil) == SQLITE_OK,
                       "cannot prepare missing-table local stats fixture")
            let missingTableStats = try GLMLocalModelStats.load(from: todayStart, to: now, databasePath: statsPath, calendar: calendar)
            try expect(missingTableStats.rows.isEmpty && missingTableStats.overall == nil,
                       "missing local stats table must be an empty snapshot")
            let missingTableBatch = try GLMLocalModelStats.loadAll(now: now, databasePath: statsPath, calendar: calendar)
            try expect(missingTableBatch.count == 3
                       && missingTableBatch.values.allSatisfy { $0.rows.isEmpty && $0.overall == nil },
                       "missing local stats table must batch-load as empty snapshots")
            try expect(sqlite3_exec(statsFixtureDB, "CREATE TABLE model_usage (unrecognized TEXT)", nil, nil, nil) == SQLITE_OK,
                       "cannot prepare incompatible local stats fixture")
            var rejectedStatsSchema = false
            do { _ = try GLMLocalModelStats.load(from: todayStart, to: now, databasePath: statsPath, calendar: calendar) }
            catch { rejectedStatsSchema = true }
            try expect(rejectedStatsSchema, "unreadable local stats silently became zero")
            var rejectedBatchSchema = false
            do { _ = try GLMLocalModelStats.loadAll(now: now, databasePath: statsPath, calendar: calendar) }
            catch { rejectedBatchSchema = true }
            try expect(rejectedBatchSchema, "unreadable local stats silently became zero (batched)")
            let missingStatsFile = try GLMLocalModelStats.load(from: todayStart, to: now,
                databasePath: root.appendingPathComponent("missing-local-stats.sqlite").path, calendar: calendar)
            try expect(missingStatsFile.rows.isEmpty, "missing local stats database was rejected")
            let missingStatsBatch = try GLMLocalModelStats.loadAll(now: now,
                databasePath: root.appendingPathComponent("missing-local-stats.sqlite").path, calendar: calendar)
            try expect(missingStatsBatch.count == 3 && missingStatsBatch.values.allSatisfy { $0.rows.isEmpty },
                       "missing local stats database must batch-load as empty snapshots")

            // ---- status.json 写盘器（GLMStatusWriter）：临时根 + 注入时钟/写入器，不读真实 status.json ----
            // 断言对照：原子写选项、心跳窗口内内容去重、内容变化立即写、≥60s 心跳必写并刷新时间戳、
            // 写盘异常不崩不污染指纹、写盘进行中新快照合并为「待写最新」不排队多次。
            // 等待排空必须用 waitForIdle：排空块在提交块内异步排期，直接 queue.sync 会排在它之前。
            var statusClock = Date(timeIntervalSince1970: 1_800_000_000)
            func statusPayload(updatedAt: String, marker: String) -> [String: Any] {
                ["updatedAt": updatedAt, "lastAttemptAt": updatedAt, "line1": "5H 42%", "marker": marker,
                 "lastSuccess": ["fiveHour": "2026-01-01T00:00:00Z"], "stale": ["fiveHour": false],
                 "resetCards": ["5h:2026-01-02 00:00"], "pendingResets": ["k2", "k1"]]
            }
            var statusWrites: [(options: Data.WritingOptions, updatedAt: String, lastAttemptAt: String, marker: String)] = []
            let statusWriter = GLMStatusWriter(directory: root.appendingPathComponent("status-writer").path,
                queue: DispatchQueue(label: "GlmUsage.self-test.status"), clock: { statusClock },
                performWrite: { data, _, options in
                    let json = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                    statusWrites.append((options, json["updatedAt"] as? String ?? "",
                                         json["lastAttemptAt"] as? String ?? "", json["marker"] as? String ?? ""))
                })
            // 1. 首次提交即写盘，且必须带 .atomic 选项
            statusWriter.submit(.init(payload: statusPayload(updatedAt: "T0", marker: "a")))
            try expect(statusWriter.waitForIdle() && statusWrites.count == 1 && statusWrites[0].options == [.atomic],
                       "status writer must persist with the .atomic option")
            // 2. 心跳窗口内内容未变（仅 updatedAt/lastAttemptAt 逐周期时间戳不同）→ 去重跳过
            statusClock = statusClock.addingTimeInterval(10)
            statusWriter.submit(.init(payload: statusPayload(updatedAt: "T10", marker: "a")))
            try expect(statusWriter.waitForIdle() && statusWrites.count == 1,
                       "unchanged status payload within the heartbeat window must be deduplicated")
            // 3. 内容变化 → 立即写
            statusWriter.submit(.init(payload: statusPayload(updatedAt: "T10", marker: "b")))
            try expect(statusWriter.waitForIdle() && statusWrites.count == 2
                       && statusWrites[1].marker == "b" && statusWrites[1].updatedAt == "T10",
                       "changed status payload must write immediately")
            // 4. 距上次成功写盘 ≥60s 心跳必写，并以最新快照刷新时间戳字段
            statusClock = statusClock.addingTimeInterval(61)
            statusWriter.submit(.init(payload: statusPayload(updatedAt: "T72", marker: "b")))
            try expect(statusWriter.waitForIdle() && statusWrites.count == 3 && statusWrites[2].updatedAt == "T72"
                       && statusWrites[2].lastAttemptAt == "T72",
                       "60s heartbeat must rewrite the timestamp fields for liveness")
            // 5. 心跳后窗口内再次去重（心跳时刻按成功写盘重置）
            statusClock = statusClock.addingTimeInterval(5)
            statusWriter.submit(.init(payload: statusPayload(updatedAt: "T77", marker: "b")))
            try expect(statusWriter.waitForIdle() && statusWrites.count == 3,
                       "post-heartbeat unchanged payload must be deduplicated again")
            // 6. 默认写入器：真实落盘可读、去重跳过时不改写文件（updatedAt 保留旧值）
            let realStatusDir = root.appendingPathComponent("status-writer-real").path
            let realWriter = GLMStatusWriter(directory: realStatusDir,
                queue: DispatchQueue(label: "GlmUsage.self-test.status-real"), clock: { statusClock })
            func readRealStatus() -> [String: Any] {
                (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: realStatusDir + "/status.json")))
                    as? [String: Any]) ?? [:]
            }
            realWriter.submit(.init(payload: statusPayload(updatedAt: "R1", marker: "real")))
            try expect(realWriter.waitForIdle()
                       && readRealStatus()["marker"] as? String == "real"
                       && readRealStatus()["updatedAt"] as? String == "R1",
                       "default status writer must persist readable JSON in the temp root")
            realWriter.submit(.init(payload: statusPayload(updatedAt: "R2", marker: "real")))
            try expect(realWriter.waitForIdle() && readRealStatus()["updatedAt"] as? String == "R1",
                       "deduplicated submit must not touch status.json")
            // 7. 写盘异常不崩、不污染指纹：失败后同内容再次提交按原样重试并成功
            struct StatusWriteBoom: Error {}
            var statusFailures = 0
            let flakyWriter = GLMStatusWriter(directory: root.appendingPathComponent("status-writer-flaky").path,
                queue: DispatchQueue(label: "GlmUsage.self-test.status-flaky"), clock: { statusClock },
                performWrite: { _, _, _ in
                    if statusFailures == 0 { statusFailures += 1; throw StatusWriteBoom() }
                    statusFailures += 1
                })
            flakyWriter.submit(.init(payload: statusPayload(updatedAt: "F1", marker: "flaky")))
            try expect(flakyWriter.waitForIdle() && statusFailures == 1,
                       "status write failure must be swallowed, not crash")
            flakyWriter.submit(.init(payload: statusPayload(updatedAt: "F1", marker: "flaky")))
            try expect(flakyWriter.waitForIdle() && statusFailures == 2,
                       "failed status write must retry on the next submit")
            // 8. 写盘进行中到来的新快照合并为「待写最新」：首写阻塞期间连提 3 次 → 总写 2 次（首 + 最新）
            let mergeQueue = DispatchQueue(label: "GlmUsage.self-test.status-merge")
            let mergeEntered = DispatchSemaphore(value: 0)
            let mergeGate = DispatchSemaphore(value: 0)
            let mergeDone = DispatchSemaphore(value: 0)
            var mergePayloads: [String] = []
            var mergeWriteCount = 0
            let mergeWriter = GLMStatusWriter(directory: root.appendingPathComponent("status-writer-merge").path,
                queue: mergeQueue, clock: { statusClock },
                performWrite: { data, _, _ in
                    let json = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                    mergePayloads.append(json["marker"] as? String ?? "")
                    mergeWriteCount += 1
                    if mergeWriteCount == 1 { mergeEntered.signal(); mergeGate.wait() }
                    if mergeWriteCount == 2 { mergeDone.signal() }
                })
            mergeWriter.submit(.init(payload: statusPayload(updatedAt: "M0", marker: "m-first")))
            _ = mergeEntered.wait(timeout: .now() + 5)   // 等首次写盘真正进入并阻塞
            mergeWriter.submit(.init(payload: statusPayload(updatedAt: "M1", marker: "m-2")))
            mergeWriter.submit(.init(payload: statusPayload(updatedAt: "M2", marker: "m-3")))
            mergeWriter.submit(.init(payload: statusPayload(updatedAt: "M3", marker: "m-latest")))
            mergeGate.signal()
            _ = mergeDone.wait(timeout: .now() + 5)
            mergeQueue.sync {}
            try expect(mergePayloads == ["m-first", "m-latest"],
                       "in-flight status writes must coalesce pending snapshots into the latest one")

            let visibleModels = TokenModelList.visible([
                (name: "GLM-5.3", tokens: 13_980_000),
                (name: "GLM-5.3-Flash", tokens: 39_830_000),
                (name: "GLM-4.6", tokens: 0)
            ])
            try expect(visibleModels.map { $0.name } == ["GLM-5.3-Flash", "GLM-5.3"]
                       && visibleModels.map { $0.tokens } == [39_830_000, 13_980_000],
                       "token model sorting or zero filter changed")
            let singleModel = TokenModelList.visible([(name: "GLM-5.3", tokens: 5_000)])
            try expect(singleModel.count == 1 && singleModel.first?.name == "GLM-5.3"
                       && singleModel.first?.tokens == 5_000,
                       "single visible model was changed")
            try expect(TokenModelList.visible([]).isEmpty
                       && TokenModelList.visible([(name: "GLM-4.6", tokens: 0)]).isEmpty,
                       "empty or all-zero model list produced detail rows")
            try expect(Fetcher.parseToolUsage(["totalUsage": ["totalNetworkSearchCount": 1,
                "totalWebReadMcpCount": Double.nan]]) == nil, "invalid MCP statistic became zero")
            for count: Any in [1e100, Double(Int.max), 1.5] {
                try expect(Fetcher.parseToolUsage(["totalUsage": ["totalNetworkSearchCount": count,
                    "totalWebReadMcpCount": 2]]) == nil,
                    "oversized or fractional MCP count was accepted")
            }
            try expect(Fetcher.parseToolUsage(["totalUsage": ["totalNetworkSearchCount": 0,
                "totalWebReadMcpCount": 2]])?.networkSearch == 0,
                "valid zero MCP count was rejected")

            let cardPayload: [String: Any] = [
                "available_five_hour_resets": [
                    ["expire_at": now.addingTimeInterval(-1).timeIntervalSince1970 * 1000],
                    ["expire_at": now.addingTimeInterval(3_600).timeIntervalSince1970 * 1000]
                ],
                "available_week_resets": ["invalid row"]
            ]
            let cards = Fetcher.parseResetCards(cardPayload, now: now)
            try expect(cards.fiveHour?.count == 1 && cards.fiveHourError == nil,
                       "expired card was counted or valid list rejected")
            try expect(cards.week == nil && cards.weekError != nil,
                       "malformed week-card list was accepted as empty")
            let missingCards = Fetcher.parseResetCards(["error": "upstream"], now: now)
            try expect(missingCards.fiveHour == nil && missingCards.week == nil
                       && missingCards.fiveHourError != nil && missingCards.weekError != nil,
                       "missing card containers were accepted as an empty response")
            let emptyCards = Fetcher.parseResetCards(["available_five_hour_resets": [],
                "available_week_resets": []], now: now)
            try expect(emptyCards.fiveHour?.isEmpty == true && emptyCards.week?.isEmpty == true
                       && emptyCards.fiveHourError == nil && emptyCards.weekError == nil,
                       "valid empty card lists were not accepted")
            try expect(GLMFreshness.availableCards([now.addingTimeInterval(-1), now.addingTimeInterval(30)],
                now: now).count == 1, "expired cached card remained available")
            try expect(ResetCards(fiveHour: [now.addingTimeInterval(-1), now.addingTimeInterval(30)],
                                  week: [now.addingTimeInterval(60), now]).availableCount(now: now) == 2,
                       "reset card count included expired cards or missed a type")
            try expect(ResetCards(fiveHour: [], week: []).availableCount(now: now) == 0,
                       "empty reset card count was not zero")
            try expect(ResetCards(fiveHour: nil, week: [now.addingTimeInterval(30)]).availableCount(now: now) == nil,
                       "incomplete reset card data was counted as a total")

            // 使用重置卡响应解析：成功 / 明确拒绝不可重试 / 5xx 可重试 / code==0 缺 used=结果未知必须可重试
            let useOK = Fetcher.parseResetUseResponse(["code": 0, "data": ["used": true]], httpStatus: 200)
            try expect(useOK.used && useOK.error == nil && !useOK.retryable,
                       "successful reset use response was rejected")
            let useRejected = Fetcher.parseResetUseResponse(["code": 40_001, "msg": "no available reset"], httpStatus: 200)
            try expect(!useRejected.used && !useRejected.retryable
                       && (useRejected.error?.contains("no available reset") ?? false),
                       "definitive reset use rejection was treated as retryable")
            let use5xx = Fetcher.parseResetUseResponse([:], httpStatus: 502)
            try expect(!use5xx.used && use5xx.retryable, "5xx reset use response was not retryable")
            let useNoFlag = Fetcher.parseResetUseResponse(["code": 0, "data": [String: Any]()], httpStatus: 200)
            try expect(!useNoFlag.used && useNoFlag.retryable,
                       "code==0 without used=true must stay retryable (unknown outcome)")
            let useFalseFlag = Fetcher.parseResetUseResponse(["code": 0, "data": ["used": false]], httpStatus: 200)
            try expect(!useFalseFlag.used && useFalseFlag.retryable,
                       "code==0 with used=false must stay retryable (unknown outcome)")
            try expect(ResetCardType.fiveHour.rawValue == "FIVE_HOUR" && ResetCardType.week.rawValue == "WEEK",
                       "reset card type wire values changed")
            // 幂等 key 跨进程持久化：读写往返 / 过期剪枝 / 损坏文件兜底
            let storeDir = root.appendingPathComponent("pending-resets", isDirectory: true).path
            GLMPendingResetStore.save(["FIVE_HOUR": .init(key: "k-fresh", createdAt: now),
                                       "WEEK": .init(key: "k-stale", createdAt: now.addingTimeInterval(-8 * 86_400))],
                                      dir: storeDir)
            let reloaded = GLMPendingResetStore.load(dir: storeDir, now: now)
            try expect(reloaded["FIVE_HOUR"]?.key == "k-fresh" && reloaded["WEEK"] == nil,
                       "pending reset store lost fresh key or kept expired one")
            try JSONSerialization.data(withJSONObject: ["unexpected": true])
                .write(to: URL(fileURLWithPath: storeDir + "/pending-resets.json"))
            try expect(GLMPendingResetStore.load(dir: storeDir, now: now).isEmpty,
                       "corrupt pending reset store was not rejected safely")

            // 身份识别只接受明确名称；订阅优先，未知或过期数据安全回退。
            let tiers: [(String, GLMPlanTier)] = [("Free", .free), ("Start", .trial), ("Trial", .trial),
                ("V1 Lite", .lite), ("V2 Lite", .lite), ("V1 Pro", .pro), ("V2 Pro", .pro),
                ("V1 Max", .max), ("V2 Max", .max), (" lite ", .lite), ("PRO", .pro),
                ("GLM Coding Max", .max), ("GLM Coding Team Standard", .teamStandard),
                ("GLM Coding Team Advanced", .teamAdvanced)]
            for (name, expected) in tiers {
                try expect(GLMPlanTier.subscription(name) == expected && expected.title != nil, "plan mapping failed: \(name)")
            }
            let planColors: [(GLMPlanTier, Int, Int, Int)] = [(.free, 148, 155, 166), (.trial, 22, 166, 161),
                (.lite, 40, 135, 232), (.pro, 139, 92, 246), (.max, 226, 162, 58),
                (.teamStandard, 226, 162, 58), (.teamAdvanced, 228, 107, 69)]
            for (tier, red, green, blue) in planColors {
                let color = tier.theme.usingColorSpace(.sRGB)!
                try expect(Int((color.redComponent * 255).rounded()) == red && Int((color.greenComponent * 255).rounded()) == green
                    && Int((color.blueComponent * 255).rounded()) == blue, "incorrect plan color")
            }
            try expect(GLMPlanTier.subscription(nil) == .unknown && GLMPlanTier.subscription("") == .unknown,
                       "missing subscription inferred as free")
            try expect(GLMPlanTier.subscription("Team Pro") == .unknown && GLMPlanTier.subscription("GLM Coding Pro Plus") == .unknown,
                       "ambiguous name mapped to a plan")
            try expect(GLMPlanTier.quota("MAX") == .max && GLMPlanTier.quota("team standard") == .unknown,
                       "quota level mapping accepted an unsupported tier")
            let proSub = SubscriptionInfo(name: "GLM Coding Pro", expireDate: nil)
            try expect(GLMPlanTier.resolve(subscription: proSub, subscriptionFresh: true, level: "max", levelFresh: true) == .pro,
                       "subscription did not take precedence")
            try expect(GLMPlanTier.resolve(subscription: proSub, subscriptionFresh: false, level: "max", levelFresh: true) == .max,
                       "stale subscription did not fall back to quota")
            try expect(GLMPlanTier.resolve(subscription: proSub, subscriptionFresh: false, level: "max", levelFresh: false) == .unknown,
                       "stale plan data remained visible")
            let ambiguous = Fetcher.parseSubscription([["status": "VALID", "productName": "Pro"], ["status": "VALID", "productName": "Max"]])
            try expect(ambiguous.0 == nil && ambiguous.1 != nil, "ambiguous subscriptions selected arbitrarily")
            let chosen = Fetcher.parseSubscription([["status": "VALID", "productName": "Pro", "inCurrentPeriod": 0],
                ["status": "VALID", "productName": "Max", "inCurrentPeriod": 1]])
            try expect(chosen.0?.name == "Max", "current subscription was not selected")
            let unknownTier = GLMPlanTier.resolve(subscription: SubscriptionInfo(name: "Mystery", expireDate: nil),
                subscriptionFresh: true, level: nil, levelFresh: true)
            try expect(unknownTier.title == nil, "unknown tier became visible")

            let emptySubscription = Fetcher.parseSubscription([["status": "EXPIRED", "productName": "Old"]])
            try expect(emptySubscription.0 == nil && emptySubscription.1 == nil, "no active subscription must be a successful empty result")
            try expect(Fetcher.parseSubscription([["productName": "Old"]]).1 != nil, "missing subscription status accepted")
            let oldSub = SubscriptionInfo(name: "Old", expireDate: now)
            let oldDate = now.addingTimeInterval(-300)
            let cleared = GLMSubscriptionFreshness.apply(fresh: nil, succeeded: true, failure: nil,
                old: oldSub, oldLastOK: oldDate, oldError: "old error", now: now)
            try expect(cleared.0 == nil && cleared.1 == now && cleared.2 == nil, "empty subscription did not clear old data")
            let retained = GLMSubscriptionFreshness.apply(fresh: nil, succeeded: false, failure: "network",
                old: oldSub, oldLastOK: oldDate, oldError: nil, now: now)
            try expect(retained.0?.name == "Old" && retained.0?.expireDate == now && retained.1 == oldDate
                       && retained.2 == "network", "failed subscription did not retain old data and freshness")
            let slowEntered = DispatchSemaphore(value: 0), releaseSlow = DispatchSemaphore(value: 0)
            let quotaArrived = DispatchSemaphore(value: 0)
            GLMRefreshDispatch.start(slowDue: true, quota: {
                DispatchQueue.global().async { quotaArrived.signal() }
            }, slow: {
                DispatchQueue.global().async { slowEntered.signal(); releaseSlow.wait() }
            })
            try expect(slowEntered.wait(timeout: .now() + 2) == .success && quotaArrived.wait(timeout: .now() + 2) == .success,
                       "quota was blocked by delayed slow request")
            releaseSlow.signal()
            let subscription = Fetcher.parseSubscription([[
                "status": "VALID", "productName": "Pro",
                "valid": "2026-09-26 18:18:52-2027-09-26 10:00:00"
            ]])
            try expect(subscription.0?.name == "Pro" && subscription.1 == nil,
                       "valid subscription was not parsed")
            try expect(subscription.0?.expireDate.map { Fmt.fullSec.string(from: $0) }
                       == "2027-09-26 10:00:00",
                       "legacy valid range did not fall back to its end date")
            let currentCycle = Fetcher.parseSubscription([[
                "status": "VALID", "productName": "GLM Coding Lite",
                "valid": "2027-09-26 10:00:00-2028-09-26 10:00:00",
                "nextRenewTime": "2027-09-26", "inCurrentPeriod": 1
            ]])
            try expect(currentCycle.0?.expireDate.map { Fmt.fullSec.string(from: $0) }
                       == "2027-09-26 10:00:00",
                       "nextRenewTime did not select the current cycle boundary")
            try expect(Fetcher.parseSubscription(["error": "upstream"]).0 == nil,
                       "invalid subscription container was accepted")

            let old5 = LimitEntry(label: "5 小时窗口", isFiveHour: true, limit: 100, used: 40,
                                  remaining: 60, usedRatio: 0.4, reset: nil)
            let last5 = now.addingTimeInterval(-1_000)
            let oldCards = [now.addingTimeInterval(3_600)]
            let fiveR = GLMFreshness.apply(fresh: partial.fiveHour, failure: partial.fiveHourError,
                old: old5, oldLastOK: last5, oldError: nil, now: now)
            try expect(fiveR.value?.used == old5.used && fiveR.lastOK == last5 && fiveR.error != nil,
                       "partial quota failure did not preserve its old value/time and expose error")
            let weekR = GLMFreshness.apply(fresh: partial.week, failure: partial.weekError,
                old: nil, oldLastOK: nil, oldError: nil, now: now)
            try expect(weekR.value?.used == 100 && weekR.lastOK == now && weekR.error == nil,
                       "valid quota window did not update independently")
            let cardsR = GLMFreshness.apply(fresh: cards.week, failure: cards.weekError,
                old: oldCards, oldLastOK: last5, oldError: nil, now: now)
            try expect(cardsR.value == oldCards && cardsR.lastOK == last5 && cardsR.error != nil,
                       "invalid card list cleared old cards or advanced last-success")
            let independentR = GLMFreshness.apply(fresh: "ok", failure: nil,
                old: nil as String?, oldLastOK: nil, oldError: nil, now: now)
            try expect(independentR.value == "ok" && independentR.lastOK == now && independentR.lastOK != last5,
                       "independent data item success time was not updated")
            let noopR = GLMFreshness.apply(fresh: nil as String?, failure: nil,
                old: "keep", oldLastOK: last5, oldError: "old error", now: now)
            try expect(noopR.value == "keep" && noopR.lastOK == last5 && noopR.error == "old error",
                       "no-data no-error round mutated retained state")
            try expect(GLMFreshness.isStale(lastSuccess: last5, hasData: true, now: now, after: 600),
                       "retained old value was not marked stale")

            let gate = RefreshGate()
            try expect(gate.begin(manual: false), "initial refresh gate did not open")
            try expect(!gate.begin(manual: false), "overlapping timer refresh started")
            try expect(!gate.begin(manual: true) && !gate.begin(manual: true),
                       "manual overlap started immediately")
            try expect(gate.finish(), "manual overlaps did not coalesce to one follow-up")
            try expect(!gate.begin(manual: false), "gate did not stay held for queued refresh")
            try expect(!gate.finish() && gate.begin(manual: false), "gate was not released after follow-up")
            try expect(!GLMRefreshSchedule.slowItemsDue(cycle: 4, manual: false)
                       && GLMRefreshSchedule.slowItemsDue(cycle: 5, manual: false)
                       && GLMRefreshSchedule.slowItemsDue(cycle: 1, manual: true),
                       "60s/300s/manual schedule is incorrect")

            let accumulator = RefreshAccumulator()
            let group = DispatchGroup()
            let queue = DispatchQueue(label: "GlmUsage.self-test.concurrent", attributes: .concurrent)
            for index in 0..<4 {
                group.enter()
                queue.async {
                    accumulator.update { current in
                        switch index {
                        case 0: current.fiveHour = old5
                        case 1: current.week = old5
                        case 2: current.tokensToday = ModelUsage(totalTokens: 1, totalCalls: 1, byModel: [])
                        default: current.tools30d = ToolUsage(networkSearch: 1, webRead: 1)
                        }
                    }
                    group.leave()
                }
            }
            group.wait()
            let combined = accumulator.snapshot()
            try expect(combined.fiveHour != nil && combined.week != nil
                       && combined.tokensToday != nil && combined.tools30d != nil,
                       "concurrent callback merges lost results")

            // 菜单栏对齐：无 badge 时正文贴左缘（旧布局不变）；有 badge 时两行正文仍同一 x，badge 向左突出
            let plain = StackImage.geometry(badge1Width: 0, badge2Width: 0, text1Width: 30, text2Width: 30)
            try expect(plain.textX == 1 && plain.badge1X == nil && plain.badge2X == nil,
                       "badge-free menubar layout drifted from the flush-left baseline")
            let mark1 = NSAttributedString(string: "⚡⚠️").size().width
            let mark2 = NSAttributedString(string: "⚠️").size().width
            let marked = StackImage.geometry(badge1Width: mark1, badge2Width: mark2,
                                             text1Width: 30, text2Width: 26)
            try expect(marked.badge1X != nil && marked.badge2X != nil && marked.textX > 1
                       && abs((marked.badge1X! + ceil(mark1)) - (marked.badge2X! + ceil(mark2))) < 0.5
                       && marked.badge1X! + ceil(mark1) <= marked.textX
                       && marked.badge2X! + ceil(mark2) <= marked.textX,
                       "badge did not hang left of the aligned 5H/7D text column")
            let line2Only = StackImage.geometry(badge1Width: 0, badge2Width: mark2,
                                                text1Width: 30, text2Width: 26)
            try expect(line2Only.badge1X == nil && line2Only.badge2X != nil
                       && line2Only.badge2X! + ceil(mark2) <= line2Only.textX,
                       "line-2-only badge shifted the shared text column without hanging left")
            // 今日单柱：柱区计入总宽且在文本右侧；高度按比例换算封顶；颜色分档 ≤70% 绿 / >70% 橙 / >90% 红
            let barGeom = StackImage.geometry(badge1Width: 0, badge2Width: 0, text1Width: 30, text2Width: 30, todayBar: true)
            try expect(barGeom.barsX != nil && barGeom.barsX! > 30
                       && abs(barGeom.width - plain.width - StackImage.TodayBar.blockWidth) < 0.01,
                       "today bar block did not extend the menubar layout to the right of the text")
            try expect(StackImage.TodayBar(ratio: 0).actualHeight == 2.5
                       && StackImage.TodayBar(ratio: 0.5).actualHeight == 8.5
                       && StackImage.TodayBar(ratio: 1).actualHeight == 17
                       && StackImage.TodayBar(ratio: 1.5).actualHeight == 17
                       && StackImage.TodayBar(ratio: 5).actualHeight == 17,
                       "today bar height mapping/clamp wrong")
            try expect(StackImage.TodayBar(ratio: 0).tier == .normal
                       && StackImage.TodayBar(ratio: 0.7).tier == .normal
                       && StackImage.TodayBar(ratio: 0.71).tier == .warn
                       && StackImage.TodayBar(ratio: 0.9).tier == .warn
                       && StackImage.TodayBar(ratio: 0.91).tier == .critical,
                       "today bar 70%/90% color tier wrong")
            try expect(StackImage.TodayBar(actual: 0, preset: 0) == nil
                       && StackImage.TodayBar(actual: -1, preset: 100) == nil,
                       "invalid today bar input was accepted")
            // 今日柱像素：ratio 0.3 时实心绿柱只占底部 y 2..7.25，细实线框（高 17.5 = 预设
            // 100%，与文字墨迹块 y∈[2,19.5] 齐平）上半段必须在柱区露出连续灰墨边线；
            // ratio 5 满框封顶——柱区墨迹不得越过文字墨迹块上下缘（y<1.5 / y>19.6）
            let barProbe = StackImage.Line(badge: "", label: "5H", value: "99%", remaining: 0.99)
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                for (ratio, capped) in [(0.3, false), (5.0, true)] {
                    guard let tiff = StackImage.make(line1: barProbe, line2: barProbe,
                                                     todayBar: StackImage.TodayBar(ratio: ratio),
                                                     appearance: NSAppearance(named: name)!).tiffRepresentation,
                          let rep = NSBitmapImageRep(data: tiff) else {
                        try expect(false, "today bar pixels did not render for \(name.rawValue)")
                        continue
                    }
                    let scale = Double(rep.pixelsHigh) / 21.0
                    let bleed = Int(ceil(0.8 * scale))   // 描边线宽一半会溢出柱区左右
                    let barLeft = max(0, Int((Double(rep.pixelsWide) / scale
                                        - Double(StackImage.TodayBar.blockWidth) + 2) * scale) - bleed)
                    let barRight = min(rep.pixelsWide, rep.pixelsWide - Int(scale) + bleed)
                    var outlineInk = 0, solidInk = 0, inkAboveTextBlock = 0, bottomEdgeInk = 0
                    for py in 0..<rep.pixelsHigh {
                        let yPt = Double(rep.pixelsHigh - 1 - py) / scale
                        for px in barLeft..<barRight {
                            guard let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB),
                                  c.alphaComponent > 0.12 else { continue }
                            let (r, g, b) = (c.redComponent, c.greenComponent, c.blueComponent)
                            let saturation = max(r, g, b) - min(r, g, b)
                            if yPt > 19.6 && c.alphaComponent > 0.3 { inkAboveTextBlock += 1 }
                            if yPt < 1.5 && c.alphaComponent > 0.3 { bottomEdgeInk += 1 }
                            if yPt > 8 && yPt < 18.5 && c.alphaComponent > 0.35 && saturation < 0.25 {
                                outlineInk += 1
                            }
                            if yPt < 7 && g > r && g > b && saturation > 0.1 { solidInk += 1 }
                        }
                    }
                    if capped {
                        try expect(inkAboveTextBlock == 0 && bottomEdgeInk == 0,
                                   "capped today bar ink spans past the text block top/bottom for \(name.rawValue)")
                    } else {
                        try expect(outlineInk >= 8 && solidInk >= 3 && bottomEdgeInk == 0,
                                   "preset frame/solid ink missing or touching canvas bottom for \(name.rawValue)")
                    }
                }
            }
            let previewLine = StackImage.Line(badge: "", label: "5H", value: "99%", remaining: 0.99)
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                let appearance = NSAppearance(named: name)!
                let green = GLMRemainingColor.color(0.99, appearance: appearance).usingColorSpace(.sRGB)
                try expect(green.map { $0.greenComponent > $0.redComponent
                                      && $0.greenComponent > $0.blueComponent } == true,
                           "99% remaining did not resolve to green for \(name.rawValue)")
                let image = StackImage.make(line1: previewLine, line2: previewLine, appearance: appearance)
                try expect(!image.isTemplate && image.cacheMode == .never
                           && image.size.width > 0 && image.tiffRepresentation != nil,
                           "menu bar uncached color image did not render for \(name.rawValue)")
            }

            // 峰谷 badge 垂直位置：🔥 墨迹（橙红系，排除绿色百分比/黑色灰阶文字）应挂在两行之间
            // —— 中心 ≈ 两行墨迹块中心 12，不再顶到画布上缘（旧 y=10.5 时墨迹 11..21），也不落到 7D 行基线
            let peakBadgeLine = StackImage.Line(badge: "🔥", label: "5H", value: "99%", remaining: 0.99)
            let plainBadgeLine = StackImage.Line(badge: "", label: "7D", value: "99%", remaining: 0.99)
            if let tiff = StackImage.make(line1: peakBadgeLine, line2: plainBadgeLine,
                                          appearance: NSAppearance(named: .aqua)!).tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff) {
                let scale = Double(rep.pixelsHigh) / 21.0
                var minPy = Int.max, maxPy = -1
                for py in 0..<rep.pixelsHigh {
                    for px in 0..<rep.pixelsWide {
                        guard let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB),
                              c.alphaComponent > 0.8 else { continue }
                        let (r, gc, b) = (c.redComponent, c.greenComponent, c.blueComponent)
                        if r > 0.55 && r > gc && r > b && max(r, gc, b) - min(r, gc, b) > 0.15 {
                            minPy = min(minPy, py); maxPy = max(maxPy, py)
                        }
                    }
                }
                let inkTop = Double(rep.pixelsHigh - minPy) / scale
                let inkBottom = Double(rep.pixelsHigh - maxPy - 1) / scale
                try expect(maxPy >= 0 && (inkTop - inkBottom) >= 10
                           && inkTop <= 19.5 && inkBottom >= 3.5
                           && (inkTop + inkBottom) / 2 >= 9 && (inkTop + inkBottom) / 2 <= 14,
                           "peak badge emoji is not hanging centered between the 5H/7D rows (ink \(inkBottom)-\(inkTop))")
            } else {
                try expect(false, "peak badge render failed; cannot verify vertical placement")
            }

            // 外观重绘必须真正改变文字颜色：浅色外观画深字，深色外观画浅字。
            func neutralInkCount(_ image: NSImage, white: Bool) -> Int {
                guard let data = image.tiffRepresentation,
                      let bitmap = NSBitmapImageRep(data: data) else { return 0 }
                var count = 0
                for y in 0..<bitmap.pixelsHigh {
                    for x in 0..<bitmap.pixelsWide {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                              color.alphaComponent > 0.8 else { continue }
                        let channels = [color.redComponent, color.greenComponent, color.blueComponent]
                        let brightness = (channels[0] + channels[1] + channels[2]) / 3
                        let grayscale = channels.allSatisfy { abs($0 - brightness) < 0.02 }
                        if grayscale && (white ? brightness > 0.8 : brightness < 0.2) { count += 1 }
                    }
                }
                return count
            }
            let neutralLine = StackImage.Line(badge: "", label: "5H", value: "50%", remaining: 0.5)
            let lightImage = StackImage.make(line1: neutralLine, line2: neutralLine,
                                             appearance: NSAppearance(named: .aqua)!)
            let darkImage = StackImage.make(line1: neutralLine, line2: neutralLine,
                                            appearance: NSAppearance(named: .darkAqua)!)
            try expect(neutralInkCount(lightImage, white: false) > 0,
                       "light appearance override did not draw dark menu bar text")
            try expect(neutralInkCount(darkImage, white: true) > 0,
                       "dark appearance override did not draw light menu bar text")

            // 更新检查：Release 版本号比较（v 前缀与 describe/dirty 尾巴剥离、逐段数值、短侧补 0、无法解析不提示）
            try expect(!UpdateCheck.isOutdated(local: "v1.0.1", remote: "v1.0.1"), "same release flagged outdated")
            try expect(UpdateCheck.isOutdated(local: "v1.0.0-1-g95952a1", remote: "v1.0.1"), "newer release not detected")
            try expect(!UpdateCheck.isOutdated(local: "v1.0.1", remote: "v1.0.0"), "older release flagged outdated")
            try expect(UpdateCheck.isOutdated(local: "v1.9", remote: "v1.10"), "segments compared as numbers, not strings")
            try expect(!UpdateCheck.isOutdated(local: "v1.10", remote: "v1.9"), "segments compared as numbers, not strings")
            try expect(!UpdateCheck.isOutdated(local: "v1.2", remote: "v1.2.0"), "shorter version not zero-padded")
            try expect(!UpdateCheck.isOutdated(local: "v1.0.0-dirty", remote: "v1.0.0"), "dirty suffix not stripped")
            try expect(UpdateCheck.isOutdated(local: "v1.0.0", remote: "v1.0.1-beta"), "prerelease suffix not stripped")
            try expect(!UpdateCheck.isOutdated(local: "unknown", remote: "v9.9.9"), "unknown local version flagged outdated")
            try expect(!UpdateCheck.isOutdated(local: "v1.0.0", remote: "unknown"), "unknown remote version flagged outdated")
            try expect(!UpdateCheck.isOutdated(local: "", remote: "v1.0.0"), "empty local version flagged outdated")
            try expect(!UpdateCheck.isOutdated(local: "abc", remote: "1.2"), "non-numeric local version flagged outdated")
            try expect(!UpdateCheck.canCompare(local: "unknown", remote: "v1.2.0"), "invalid local version accepted")
            try expect(!UpdateCheck.canCompare(local: "v1.2.0", remote: "unknown"), "invalid remote version accepted")
            try expect(UpdateCheck.canCompare(local: "v1.2.0-3-g123", remote: "v1.3.0"), "valid release comparison rejected")

            try expect(UpdateCheck.displayNotes("  ") == "本版本暂未提供详细更新说明", "empty notes fallback")
            try expect(UpdateCheck.displayNotes("## 新增\n- **功能**") == "新增\n• 功能", "notes formatting")
            try expect(GLMPanelBackgroundStyle.parse(nil) == .solid && GLMPanelBackgroundStyle.parse("bad") == .solid, "background default")
            try expect(GLMPanelBackgroundStyle.liquidGlass.effective(liquidSupported: false, reduceTransparency: false) == .classicMaterial, "background legacy fallback")
            try expect(GLMPanelBackgroundStyle.liquidGlass.effective(liquidSupported: true, reduceTransparency: true) == .solid, "background transparency fallback")

            let defaultLayout = GLMPanelLayout.default
            try expect(defaultLayout.order == GLMPanelCardID.allCases, "layout default order")
            try expect(defaultLayout.visibleOrder == GLMPanelCardID.allCases, "layout default visibility")
            // 9 张卡：模型速度/缓存命中默认可见，依次位于末两位（旧配置迁移时同样追加末尾）
            try expect(GLMPanelCardID.allCases.count == 10
                       && defaultLayout.order.suffix(2) == [.speed, .cache]
                       && defaultLayout.isVisible(.speed) && defaultLayout.isVisible(.cache)
                       && GLMPanelCardID.speed.title == "模型速度" && GLMPanelCardID.cache.title == "缓存命中",
                       "speed/cache cards must be visible last two of the default 10-card layout")

            var customLayout = defaultLayout
            customLayout.setVisible(false, for: .mcp)
            customLayout.move(.daily, direction: .up)
            try expect(customLayout.visibleOrder == [.quota, .peak, .resetCards, .daily, .usage, .cycle, .history, .speed, .cache],
                       "layout hide or move")
            try expect(!customLayout.isVisible(.mcp) && customLayout.order.count == 10, "hidden card removed from editor order")

            let roundTrip = GLMPanelLayout.decode(try customLayout.encoded())
            try expect(roundTrip == customLayout, "layout JSON round trip")
            try expect(GLMPanelLayout.decode(Data("bad".utf8)) == .default, "invalid layout did not fall back")

            let legacyJSON = #"{"order":["usage","quota","daily","usage","futureCard"],"hidden":["mcp","futureCard"]}"#.data(using: .utf8)
            let migrated = GLMPanelLayout.decode(legacyJSON)
            try expect(migrated.order == [.peak, .resetCards, .usage, .quota, .daily, .cycle, .history, .mcp, .speed, .cache],
                       "legacy order/new card insertion")
            try expect(migrated.hidden == [.mcp], "unknown hidden ID retained")
            try expect(migrated.isVisible(.peak) && migrated.isVisible(.resetCards) && migrated.isVisible(.history), "missing new cards hidden by default")

            var allHidden = GLMPanelLayout.default
            for id in GLMPanelCardID.allCases { allHidden.setVisible(false, for: id) }
            try expect(allHidden.visibleOrder.isEmpty && allHidden.order.count == 10, "all-hidden state rejected")

            // 拖放目标位置等价模型：首项移到末尾、末项移到开头、同位置不变、越界钳制
            var moveLayout = GLMPanelLayout.default
            moveLayout.move(.quota, to: 99)
            try expect(moveLayout.order == [.peak, .resetCards, .usage, .daily, .cycle, .history, .mcp, .speed, .cache, .quota],
                       "move first to end")
            moveLayout.move(.quota, to: -3)
            try expect(moveLayout.order == GLMPanelCardID.allCases, "move last back to start clamps to 0")
            moveLayout.move(.peak, to: 1)
            try expect(moveLayout.order == GLMPanelCardID.allCases, "move to same position is a no-op")
            moveLayout.move(.mcp, to: 3)
            try expect(moveLayout.order == [.quota, .peak, .resetCards, .mcp, .usage, .daily, .cycle, .history, .speed, .cache],
                       "move to middle")

            let suite = "GLMLayoutTest.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            customLayout.save(to: defaults)
            try expect(GLMPanelLayout.load(from: defaults) == customLayout, "UserDefaults layout round trip")

            // 面板内容快照（L1 无变化跳过重建的正确性前提）：显式字段相等性、量化稳定性
            // 与结构变化分类。快照相等 ⇔ 渲染内容相等；禁止 String(reflecting:) 深比较。
            let baseSnapshot = GLMPanelSnapshot()
            try expect(baseSnapshot == GLMPanelSnapshot(), "snapshot baseline equality")
            try expect(!baseSnapshot.containsStructuralChange(to: GLMPanelSnapshot()), "identical snapshot is not structural")
            for id in GLMPanelCardID.allCases {
                try expect(!baseSnapshot.cardDiffers(from: GLMPanelSnapshot(), id: id), "identical snapshot per-card diff \(id)")
            }
            // 每张卡与头/底字段的变化都必须被快照捕获（抽查代表字段）
            var dataSnapshot = baseSnapshot
            dataSnapshot.quota.fiveHour.percentText = "42%"
            try expect(baseSnapshot != dataSnapshot && baseSnapshot.cardDiffers(from: dataSnapshot, id: .quota), "quota percent change captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.peak.isPeak = true
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .peak), "peak flip captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.resetCards.rows = [.init(name: "5 小时卡", detail: "明天 08:00 过期", warning: false)]
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .resetCards), "reset card rows captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.usage.today.models = [.init(name: "glm-4.7", tokensText: "1.20M")]
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .usage), "usage model detail captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.daily.buckets = [GLMDayBucket(day: Date(timeIntervalSince1970: 1_800_000_000), tokens: 1)]
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .daily), "daily buckets captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.history.browser.selectedCycleID = UUID()
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .history), "history browser captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.mcp.contentLine = "网络搜索 1 次 · 网页读取 1 次"
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .mcp), "mcp content captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.speed.rows = [.init(name: "glm-5.3-flashx", statA: "153 tok/s", statB: "首字2.3s")]
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .speed), "speed rows captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.cache.contentLine = "今日暂无数据"
            try expect(baseSnapshot.cardDiffers(from: dataSnapshot, id: .cache), "cache content captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.accountEmail = "user@example.com"
            try expect(baseSnapshot != dataSnapshot, "header email captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.updateMessage = "预览：当前已是最新版本"
            try expect(baseSnapshot != dataSnapshot, "footer message captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.lastAttemptText = "14:32"
            try expect(baseSnapshot != dataSnapshot, "footer last-attempt captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.quotaLastOKText = "14:32"
            try expect(baseSnapshot != dataSnapshot, "footer quota last-OK captured")
            dataSnapshot = baseSnapshot
            dataSnapshot.refreshInFlight = true
            try expect(baseSnapshot != dataSnapshot, "footer refresh-in-flight captured")
            try expect(!baseSnapshot.containsStructuralChange(to: dataSnapshot), "refresh-in-flight is footer-local, not structural")
            // 量化稳定性：亚 0.5% 漂移不产生快照差异（否则 10s 刷新会每轮打脏快照）；
            // 真实跨档位变化仍然被捕
            let smallDrift = GLMPanelSnapshot.quantizedRatio(0.32)
            let sameBucket = GLMPanelSnapshot.quantizedRatio(0.322)
            let nextBucket = GLMPanelSnapshot.quantizedRatio(0.36)
            try expect(smallDrift.band == sameBucket.band && smallDrift.fill == sameBucket.fill, "sub-0.5% drift quantized away")
            try expect(smallDrift.fill != nextBucket.fill && smallDrift.band != GLMPanelSnapshot.quantizedRatio(0.795).band,
                       "real ratio change survives quantization")
            let browserA = GLMQuotaHistoryBrowser()
            var browserB = browserA
            try expect(browserA == browserB, "browser equatable synthesized")
            browserB.loadedLimit += 12
            try expect(browserA != browserB, "browser loadedLimit change captured")
            // 结构变化分类：布局/展开收起/横幅/进度行 → 整棵重建；卡内数值变化 → 逐卡
            dataSnapshot = baseSnapshot
            dataSnapshot.layout.setVisible(false, for: .mcp)
            try expect(baseSnapshot.containsStructuralChange(to: dataSnapshot), "layout change is structural")
            dataSnapshot = baseSnapshot
            dataSnapshot.structure.mcpExpanded = false
            try expect(baseSnapshot.containsStructuralChange(to: dataSnapshot), "expansion change is structural")
            dataSnapshot = baseSnapshot
            dataSnapshot.updateConfirmation = .init(tag: "v1", notes: "n")
            try expect(baseSnapshot.containsStructuralChange(to: dataSnapshot), "confirmation banner is structural")
            dataSnapshot = baseSnapshot
            dataSnapshot.updateProgressActive = true
            try expect(baseSnapshot.containsStructuralChange(to: dataSnapshot), "progress row is structural")
            dataSnapshot = baseSnapshot
            dataSnapshot.showingCardSettings = true
            try expect(baseSnapshot.containsStructuralChange(to: dataSnapshot), "settings page is structural")
            dataSnapshot = baseSnapshot
            dataSnapshot.quota.fiveHour.percentText = "42%"
            try expect(!baseSnapshot.containsStructuralChange(to: dataSnapshot), "card data change is not structural")

            let surfaceCard = GLMPanelCard()
            var previousFill: CGColor?
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                surfaceCard.appearance = NSAppearance(named: name)
                surfaceCard.updateLayer()
                guard let fill = surfaceCard.layer?.backgroundColor,
                      let border = surfaceCard.layer?.borderColor else {
                    throw Failure(description: "panel card colors missing")
                }
                try expect(abs(fill.alpha - 0.035) < 0.001 && abs(border.alpha - 0.09) < 0.001,
                           "panel card opacity changed for \(name.rawValue)")
                try expect(surfaceCard.layer?.borderWidth == 0.5 && surfaceCard.layer?.shadowOpacity == 0,
                           "panel card border or shadow changed")
                if let previousFill = previousFill {
                    try expect(fill != previousFill, "panel card color did not respond to appearance")
                }
                previousFill = fill
            }
            // 更新检查与脚本都只认附件完整的 Release；最新空 Release 不遮挡最近可安装版本
            let completeRelease: [String: Any] = [
                "tag_name": "v1.0.11", "draft": false, "prerelease": false,
                "assets": [["name": "GlmUsage.zip"], ["name": "GlmUsage.zip.sha256"]],
            ]
            let emptyRelease: [String: Any] = [
                "tag_name": "v1.0.12", "draft": false, "prerelease": false, "assets": [],
            ]
            let zipOnlyRelease: [String: Any] = [
                "tag_name": "v1.0.13", "draft": false, "prerelease": false,
                "assets": [["name": "GlmUsage.zip"]],
            ]
            try expect(UpdateCheck.latestDownloadableTag(in: [emptyRelease, completeRelease]) == "v1.0.11",
                       "empty latest release hid downloadable release")
            try expect(UpdateCheck.latestDownloadableTag(in: [zipOnlyRelease]) == nil,
                       "release without SHA256 accepted")
            try expect(UpdateCheck.latestDownloadableTag(in: [emptyRelease]) == nil,
                       "release without assets accepted")
            var notedRelease = completeRelease; notedRelease["body"] = "测试说明"
            let selectedRelease = UpdateCheck.latestDownloadableRelease(in: [emptyRelease, notedRelease])
            try expect(selectedRelease?.tag == "v1.0.11" && selectedRelease?.notes == "测试说明", "notes belong to selected release")
            var prerelease = completeRelease
            prerelease["prerelease"] = true
            try expect(UpdateCheck.latestDownloadableTag(in: [prerelease, completeRelease]) == "v1.0.11",
                       "prerelease not skipped")

            // ---- 每日用量：严格解析/聚合/比较（合成 fixture；2026-11-06 真实接口只读验收已过）----
            // 生产 Gate 已开启，口径 = 验收口径（granularity=daily、"yyyy-MM-dd" 日标签）；
            // 此断言防止口径漂移时无人察觉：若未来验收推翻日粒度口径，须同步翻转此断言
            try expect(GLMDailyUsage.productionGateConfirmed == true,
                       "production daily gate must stay on after 2026-11-06 real-interface verification")
            let shanghai = TimeZone(identifier: "Asia/Shanghai")!
            var shanghaiCal = Calendar(identifier: .gregorian)
            shanghaiCal.timeZone = shanghai
            func shDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
                shanghaiCal.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
            }
            // 合法序列：两模型按下标对齐 → 逐日求和（2026-11-06 真实验收口径：日粒度 yyyy-MM-dd）
            let okTimeline = GLMDailyUsage.parseTimeline([
                "x_time": ["2026-11-03", "2026-11-04", "2026-11-05"],
                "modelDataList": [
                    ["modelName": "glm-5.3", "tokensUsage": [100, 200, 0]],
                    ["modelName": "glm-5.3-flash", "tokensUsage": [0, 50, 50]]
                ]
            ], timeZone: shanghai)
            try expect(okTimeline?.totals == [100, 250, 50], "valid timeline totals wrong")

            // 异常序列整体拒绝（未知不得当 0）
            func rejected(_ mutate: (inout [String: Any]) -> Void) -> Bool {
                var payload: [String: Any] = [
                    "x_time": ["2026-11-04", "2026-11-05"],
                    "modelDataList": [["modelName": "m", "tokensUsage": [1, 2]]]
                ]
                mutate(&payload)
                return GLMDailyUsage.parseTimeline(payload, timeZone: shanghai) == nil
            }
            try expect(rejected { $0.removeValue(forKey: "x_time") }, "missing x_time accepted")
            try expect(rejected { $0["x_time"] = "oops" }, "non-array x_time accepted")
            try expect(rejected { $0.removeValue(forKey: "modelDataList") }, "missing modelDataList accepted")
            try expect(rejected { $0["modelDataList"] = [] }, "empty modelDataList accepted")
            try expect(rejected { $0["modelDataList"] = "oops" }, "non-array modelDataList accepted")
            try expect(rejected {
                var labels = $0["x_time"] as? [String] ?? []
                labels[1] = "2026/11/05"
                $0["x_time"] = labels
            }, "separator-loose label accepted")
            try expect(rejected {
                var labels = $0["x_time"] as? [String] ?? []
                labels[1] = "2026-11-5"
                $0["x_time"] = labels
            }, "non-zero-padded label accepted")
            try expect(rejected {
                var labels = $0["x_time"] as? [String] ?? []
                labels[1] = "2026-11-05 01:00:00"
                $0["x_time"] = labels
            }, "hour-format label accepted")
            try expect(rejected {
                var labels = $0["x_time"] as? [String] ?? []
                labels[1] = "garbage"
                $0["x_time"] = labels
            }, "garbage label accepted")
            try expect(rejected {
                var labels = $0["x_time"] as? [String] ?? []
                labels[1] = labels[0]
                $0["x_time"] = labels
            }, "duplicate label accepted")
            try expect(rejected {
                var models = $0["modelDataList"] as? [[String: Any]] ?? []
                models[0]["tokensUsage"] = [1]
                $0["modelDataList"] = models
            }, "tokensUsage length mismatch accepted")
            try expect(rejected {
                var models = $0["modelDataList"] as? [[String: Any]] ?? []
                models[0]["tokensUsage"] = [1, -2]
                $0["modelDataList"] = models
            }, "negative token accepted")
            try expect(rejected {
                var models = $0["modelDataList"] as? [[String: Any]] ?? []
                models[0]["tokensUsage"] = [1, NSNull()]
                $0["modelDataList"] = models
            }, "null token accepted")
            try expect(rejected {
                var models = $0["modelDataList"] as? [[String: Any]] ?? []
                models[0]["tokensUsage"] = [1, true]
                $0["modelDataList"] = models
            }, "boolean token accepted")
            try expect(rejected {
                var models = $0["modelDataList"] as? [[String: Any]] ?? []
                models[0]["tokensUsage"] = [1, "NaN"]
                $0["modelDataList"] = models
            }, "non-finite token accepted")

            // 同名模型重复行 → 双计风险，整体拒绝；求和溢出 → 拒绝
            try expect(rejected {
                $0["modelDataList"] = [["modelName": "glm-5.3", "tokensUsage": [1, 2]],
                                       ["modelName": "glm-5.3", "tokensUsage": [3, 4]]]
            }, "duplicate model name accepted")
            try expect(rejected {
                $0["x_time"] = ["2026-11-05"]
                $0["modelDataList"] = [["modelName": "a", "tokensUsage": [1e308]],
                                       ["modelName": "b", "tokensUsage": [1e308]]]
            }, "overflowing model sum accepted")

            // 聚合（日粒度直映射口径）：桶 = 今日-29 ... 今日（含今日部分累计）；窗口外丢弃；缺日 = nil
            let frameNow = shDate(2026, 11, 6, 15)
            let windowStart = frameNow.addingTimeInterval(-30 * 86400)   // 2026-10-07 15:00 → 起点日=今日-30，止步窗外
            let frameTimes: [Date] = [shDate(2026, 10, 6), shDate(2026, 10, 7),
                                      shDate(2026, 11, 5), shDate(2026, 11, 6)]
            let frameTotals: [Double] = [100, 7, 240, 999]
            let frame = GLMDailyUsage.frame(from: GLMDailyUsage.Timeline(times: frameTimes, totals: frameTotals),
                                            calendar: shanghaiCal, now: frameNow, coverageStart: windowStart)
            try expect(frame?.count == 30, "daily frame must have 30 buckets")
            try expect(frame?.first?.day == shDate(2026, 10, 8) && frame?.first?.tokens == nil,
                       "oldest bucket must be today-29 without records (nil, not zero)")
            try expect(frame?.last?.day == shDate(2026, 11, 6) && frame?.last?.tokens == 999,
                       "last bucket must be today with its partial-day total")
            try expect(frame?.contains(where: { $0.day == shDate(2026, 11, 5) && $0.tokens == 240 }) == true,
                       "yesterday bucket wrong")
            try expect(frame?.contains(where: { $0.day == shDate(2026, 10, 6) }) == false,
                       "label before oldest leaked into frame")
            try expect(frame?.contains(where: { $0.day == shDate(2026, 10, 7) }) == false,
                       "window-start day (today-30) must stay outside the today-inclusive frame")
            try expect(frame?.contains(where: { $0.day == shDate(2026, 11, 4) && $0.tokens == nil }) == true,
                       "day without records became zero")
            // 非有限日总量防御（直接构造 Timeline 的越界用法也不得漏过）
            let badFrame = GLMDailyUsage.frame(
                from: GLMDailyUsage.Timeline(times: [shDate(2026, 11, 5)], totals: [.infinity]),
                calendar: shanghaiCal, now: frameNow)
            try expect(badFrame == nil, "non-finite day total accepted")

            // 本周期额度分配：每日 credits 解析（字符串小数/零日），异常整体拒绝
            let okCredits = Fetcher.parseDailyCredits([
                "timezone": "Asia/Shanghai",
                "series": [["date": "2026-11-10", "totalCredits": "11258.9632"],
                           ["date": "2026-11-11", "totalCredits": "0"],
                           ["date": "2026-11-12", "totalCredits": 42.5]]
            ])
            try expect(okCredits?["2026-11-10"] == 11_258.9632 && okCredits?["2026-11-11"] == 0
                       && okCredits?["2026-11-12"] == 42.5, "daily credits parse wrong")
            func creditsRejected(_ mutate: (inout [String: Any]) -> Void) -> Bool {
                var payload: [String: Any] = [
                    "timezone": "Asia/Shanghai",
                    "series": [["date": "2026-11-10", "totalCredits": "1"],
                               ["date": "2026-11-11", "totalCredits": "2"]]
                ]
                mutate(&payload)
                return Fetcher.parseDailyCredits(payload) == nil
            }
            try expect(creditsRejected { $0.removeValue(forKey: "timezone") }, "missing timezone accepted")
            try expect(creditsRejected { $0["timezone"] = "UTC" }, "foreign timezone accepted")
            try expect(creditsRejected { $0.removeValue(forKey: "series") }, "missing series accepted")
            try expect(creditsRejected { $0["series"] = [] }, "empty series accepted")
            try expect(creditsRejected {
                var rows = $0["series"] as? [[String: Any]] ?? []
                rows[1]["date"] = "2026/11/11"
                $0["series"] = rows
            }, "separator-loose credit date accepted")
            try expect(creditsRejected {
                var rows = $0["series"] as? [[String: Any]] ?? []
                rows[1]["date"] = "2026-11-10"
                $0["series"] = rows
            }, "duplicate credit date accepted")
            try expect(creditsRejected {
                var rows = $0["series"] as? [[String: Any]] ?? []
                rows[1]["totalCredits"] = "-3"
                $0["series"] = rows
            }, "negative credits accepted")
            try expect(creditsRejected {
                var rows = $0["series"] as? [[String: Any]] ?? []
                rows[1].removeValue(forKey: "totalCredits")
                $0["series"] = rows
            }, "missing credits accepted")
            try expect(creditsRejected {
                var rows = $0["series"] as? [[String: Any]] ?? []
                rows[1]["totalCredits"] = "NaN"
                $0["series"] = rows
            }, "non-finite credits accepted")

            // 权重分摊与动态递推（2026-11：11-10 周二 … 11-16 周一，恒 5 工作日 + 2 周末日）。
            // limit 10000，重置 11-17 14:00 → 固定分组 D1 = 11-10（reset−7）… D7 = 11-16（reset−1），
            // now = 11-13 10:00（今天 = D4，今日未结束）。周期已用 3000，接口日值
            // 11-11=0、11-12=800、11-13=1200 → 首日(11-10)推导 = 3000−2000 = 1000。
            let cycleReset = shDate(2026, 11, 17, 14)
            let cycleNow = shDate(2026, 11, 13, 10)
            let cycleDaily = ["2026-11-11": 0.0, "2026-11-12": 800.0, "2026-11-13": 1200.0]
            func buildCycle(limit: Double, used: Double, daily: [String: Double]?,
                            reset: Date? = cycleReset, now: Date = cycleNow) -> GLMCycleBudget? {
                GLMCycleBudget.build(limit: limit, used: used, reset: reset, now: now,
                                     daily: daily, calendar: shanghaiCal)
            }
            let cycle = buildCycle(limit: 10_000, used: 3_000, daily: cycleDaily)
            try expect(cycle?.days.count == 7, "cycle must have exactly 7 day groups")
            try expect(cycle?.days.first?.date == shDate(2026, 11, 10)
                       && cycle?.days.last?.date == shDate(2026, 11, 16),
                       "cycle day span wrong (must be reset−7…reset−1, fixed by reset)")
            try expect(abs(cycle!.days.reduce(0) { $0 + $1.weight } - 1.0) < 1e-9,
                       "cycle weights must sum to exactly 1")
            try expect(cycle!.days[0].preset == 1_800 && !cycle!.days[0].isWeekend,
                       "weekday preset must be 18% of limit")
            try expect(cycle!.days[4].preset == 500 && cycle!.days[4].isWeekend
                       && cycle!.days[5].preset == 500 && cycle!.days[5].isWeekend,
                       "weekend (Sat/Sun) preset must be 5% of limit")
            try expect(cycle!.days[0].actual == 1_000 && cycle!.days[1].actual == 0
                       && cycle!.days[2].actual == 800 && cycle!.days[3].actual == 1_200,
                       "first-day derivation or series lookup wrong")
            try expect(cycle!.days[4].actual == nil && cycle!.days[6].actual == nil,
                       "future days must have no actual bar")
            try expect(cycle!.days[0].dynamic == 1_800, "first-day dynamic must equal full-budget share")
            try expect(abs(cycle!.days[3].dynamic! - 8_200 * 0.18 / 0.46) < 0.01,
                       "today dynamic must show its start-of-day walk budget")
            try expect(abs(cycle!.days[4].dynamic! - 7_000 * 0.05 / 0.28) < 0.01
                       && abs(cycle!.days[6].dynamic! - 7_000 * 0.18 / 0.28) < 0.01,
                       "future dynamic must snapshot current remaining by preset ratio")
            try expect(cycle!.days[4].dynamic == cycle!.days[5].dynamic,
                       "future same-weight weekend bars must be flat")
            try expect(cycle!.days[6].dynamic! < 7_000,
                       "last day must not absorb the whole remaining budget")
            try expect(cycle!.days[5].dynamic! > cycle!.days[5].preset,
                       "underspent cycle must show future dynamics above preset")
            let futureSum = (4...6).reduce(0.0) { sum, k in sum + cycle!.days[k].dynamic! }
            try expect(abs(futureSum - 7_000) < 0.01,
                       "future dynamic bars must sum exactly to current remaining")
            try expect(cycle!.days[4].dynamic != nil, "future day must still carry a dynamic bar")
            // 未超支 → 后续上调（未来日动态 > 静态预设）；超支 → 下调/归零
            let underBudget = buildCycle(limit: 10_000, used: 500,
                                         daily: ["2026-11-11": 0, "2026-11-12": 100, "2026-11-13": 100])
            try expect(underBudget!.days[0].actual == 300, "under-budget first-day derivation wrong")
            try expect(underBudget!.days[4].dynamic! > underBudget!.days[4].preset,
                       "underspent cycle must raise later dynamic budgets")
            // 超额耗尽（used > limit 的合法窗口态）：中间步超支 → 后续动态钳零
            let overBudget = buildCycle(limit: 10_000, used: 10_100,
                                        daily: ["2026-11-11": 0, "2026-11-12": 2_000, "2026-11-13": 2_600])
            try expect(overBudget!.days[0].actual == 5_500, "over-budget first-day derivation wrong")
            try expect(overBudget!.days[4].dynamic == 0 && overBudget!.days[6].dynamic == 0,
                       "exhausted cycle must clamp later dynamic budgets to zero")
            // 中间日缺失 → 首日无法精确推导（不造数），其后动态不可信
            let gapped = buildCycle(limit: 10_000, used: 3_000, daily: ["2026-11-13": 1_200])
            try expect(gapped!.days[0].actual == nil && gapped!.days[1].actual == nil,
                       "missing series day must not be fabricated")
            try expect(gapped!.days[0].dynamic == 1_800 && gapped!.days[1].dynamic == nil,
                       "gap must only invalidate subsequent dynamics, not earlier ones")
            try expect(gapped!.days[3].actual == 1_200, "existing series value must survive a gap elsewhere")
            try expect(gapped!.days[6].dynamic == nil,
                       "gap must invalidate future snapshots too (current remaining unknowable)")
            // 非法输入：无额度/无重置/重置已过/重置超 7 天 → 整体降级
            try expect(buildCycle(limit: 0, used: 0, daily: cycleDaily) == nil, "zero limit accepted")
            try expect(buildCycle(limit: 10_000, used: 3_000, daily: cycleDaily, reset: nil) == nil,
                       "nil reset accepted")
            try expect(buildCycle(limit: 10_000, used: 3_000, daily: cycleDaily,
                                  reset: shDate(2026, 11, 12, 9)) == nil, "past reset accepted")
            try expect(buildCycle(limit: 10_000, used: 3_000, daily: cycleDaily,
                                  reset: shDate(2026, 11, 25, 9)) == nil, "reset beyond one cycle accepted")
            // 周期刚开始（重置卡/刚过重置点）：固定分组 D1 = reset−7 = 今天（11-12），首日
            // 推导 = 全部周期已用，未来动态正常（旧的末日锚定曾把今天排除在组外 → 全未知）
            let fresh = buildCycle(limit: 10_000, used: 2_224, daily: [:],
                                   reset: shDate(2026, 11, 19, 14), now: shDate(2026, 11, 12, 15))
            try expect(fresh?.days.first?.date == shDate(2026, 11, 12)
                       && fresh?.days.last?.date == shDate(2026, 11, 18),
                       "fresh cycle must include today as D1 (reset−7)")
            try expect(fresh!.days[0].actual == 2_224,
                       "fresh-cycle first day must derive the whole cycle usage")
            try expect(fresh!.days[1].dynamic != nil && fresh!.days[6].dynamic != nil,
                       "fresh-cycle future dynamics must not be unknown")
            try expect(abs(fresh!.days[1].dynamic! - 7_776 * 0.18 / 0.82) < 0.01
                       && abs(fresh!.days[2].dynamic! - 7_776 * 0.05 / 0.82) < 0.01,
                       "fresh-cycle snapshot must spread remaining over strictly-future weights")
            try expect(fresh!.days[1].dynamic! < 1_800,
                       "fresh-cycle overspend (used 2224 > day-one preset 1800) must push dynamics below preset")
            // 分组固定不滑动：重置日 11-19 的周期，今天 11-13 时分组仍 11-12..11-18——
            // 旧「以重置日收尾」锚点会滑到 11-13..11-19，把周期起点日的量错并给 D1
            let fixed = buildCycle(limit: 10_000, used: 3_000, daily: ["2026-11-13": 1_200],
                                   reset: shDate(2026, 11, 19, 14), now: shDate(2026, 11, 13, 12))
            try expect(fixed?.days.first?.date == shDate(2026, 11, 12)
                       && fixed?.days.last?.date == shDate(2026, 11, 18),
                       "cycle groups must stay fixed by reset, not slide with today")
            // 重置日上午（now = 11-19 09:00 < 14:20 重置点）：今天不在组内（8 自然日投影成 7 柱，
            // 重置日本身永不进组），全部 7 天已过、futureDayCount = 0，D1 = 减法 =
            // 周期起点日下午 + 重置日上午（同星期几拼接），总量与官方配平
            let lastMorning = buildCycle(limit: 10_000, used: 4_000,
                                         daily: ["2026-11-13": 500, "2026-11-14": 500, "2026-11-15": 500,
                                                 "2026-11-16": 500, "2026-11-17": 500, "2026-11-18": 500],
                                         reset: shDate(2026, 11, 19, 14), now: shDate(2026, 11, 19, 9))
            try expect(lastMorning?.days.first?.date == shDate(2026, 11, 12)
                       && lastMorning?.days.last?.date == shDate(2026, 11, 18),
                       "reset-morning groups must stay D1..D7 (reset day itself never enters the group)")
            try expect(lastMorning!.days[0].actual == 1_000
                       && lastMorning!.futureDayCount(now: shDate(2026, 11, 19, 9), calendar: shanghaiCal) == 0,
                       "reset-morning D1 must fold both partial days (start-afternoon + reset-morning)")

            // 日粒度口径下无小时网格/DST 敏感逻辑（原 23/25 小时日用例随网格推断一并移除；
            // 标签→日期换算由 parseTimeline 的 round-trip 校验与 timeZone 参数保证）

            // 比较（PRD §6.3）：持平/新增/百分比/缺失；缺失不能当 0
            func bucket(_ tokens: Double?) -> GLMDayBucket {
                GLMDayBucket(day: shDate(2026, 11, 5), tokens: tokens)
            }
            try expect(GLMUsageComparison.outcome(current: 0, base: 0) == .flat, "both-zero must be 持平")
            try expect(GLMUsageComparison.outcome(current: 1500, base: 0).text == "新增 1.50K", "base-zero must be 新增")
            try expect(GLMUsageComparison.outcome(current: 1074, base: 1000).text == "+7.4%", "percent text wrong")
            try expect(GLMUsageComparison.outcome(current: 926, base: 1000).text == "-7.4%", "negative percent text wrong")
            try expect(GLMUsageComparison.outcome(current: 1074, base: 1000).direction == .increase
                       && GLMUsageComparison.outcome(current: 926, base: 1000).direction == .decrease
                       && GLMUsageComparison.outcome(current: 1, base: 0).direction == .increase
                       && GLMUsageComparison.outcome(current: 0, base: 0).direction == .neutral
                       && GLMUsageComparison.outcome(current: nil, base: 1).direction == .neutral,
                       "comparison direction classification wrong")
            try expect(GLMUsageComparison.outcome(current: 1000, base: 1000) == .flat, "equal values must be 持平")
            try expect(GLMUsageComparison.outcome(current: 9998, base: 10000) == .flat, "tiny negative pct must be flat (no -0.0%)")
            try expect(GLMUsageComparison.outcome(current: 10002, base: 10000) == .flat, "tiny positive pct must be flat")
            try expect(GLMUsageComparison.outcome(current: 9990, base: 10000).text == "-0.1%", "just above flat threshold must still show percent")
            try expect(GLMUsageComparison.outcome(current: 1000, base: nil) == .insufficient, "missing base became zero")
            try expect(GLMUsageComparison.sum([bucket(1), bucket(nil), bucket(1)]) == nil,
                       "sum treated missing day as zero")
            try expect(GLMUsageComparison.sum([bucket(0), bucket(0)]) == 0, "zero-day sum rejected")
            let sparsePair = GLMUsageComparison.dailyPair(buckets: [bucket(nil), bucket(1), bucket(2), bucket(nil),
                bucket(nil), bucket(nil), bucket(nil), bucket(nil), bucket(nil), bucket(nil), bucket(nil), bucket(nil),
                bucket(10), bucket(10), bucket(10), bucket(10), bucket(10), bucket(10), bucket(10)])
            try expect(sparsePair.weekOnWeek == .insufficient, "14-day coverage not proven but compared")
            let fullPair = GLMUsageComparison.dailyPair(buckets:
                Array(repeating: bucket(10), count: 13) + [bucket(20)])
            try expect(fullPair.dayOnDay.text == "+100.0%" && fullPair.weekOnWeek.text == "+14.3%",
                       "dailyPair math wrong (20v10 day, 80v70 week)")
            try expect(fullPair.dayOnDay.isMuted == false && sparsePair.weekOnWeek.isMuted == true,
                       "comparison muted flag wrong")

            // 头部邮箱门禁（resolveAccountEmail 全集成路径，不读真实凭据）：
            // env 覆盖 / 单候选 / 多候选 / 无有效 OAuth → 一律隐藏；仅纯 OAuth 回退 + rawProfile.email 展示
            let userEmailJSON = #"{"id":"x","username":"User","displayName":"User","rawProfile":{"email":"User@Example.com"}}"#
            let userNameLikeJSON = #"{"id":"x","username":"user@example.com","displayName":"user@example.com","rawProfile":{"name":"user@example.com"}}"#
            let topLevelEmailJSON = #"{"id":"x","email":"user@example.com"}"#
            // 假凭据仅在内存中生成，覆盖 v1 解密、v2 降级及 API Key 覆盖。
            let fixtureSecret = "offline-fixture-secret"
            let fixtureKey = SymmetricKey(data: SHA256.hash(data: Data(fixtureSecret.utf8)))
            let fixtureBox = try AES.GCM.seal(Data("fixture-token".utf8), using: fixtureKey)
            func b64url(_ data: Data) -> String {
                data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            }
            let fixtureV1 = "enc:v1:" + b64url(Data(fixtureBox.nonce)) + "." + b64url(fixtureBox.tag) + "." + b64url(fixtureBox.ciphertext)
            let fixtureInfoBox = try AES.GCM.seal(Data(userEmailJSON.utf8), using: fixtureKey)
            let fixtureInfo = "enc:v1:" + b64url(Data(fixtureInfoBox.nonce)) + "." + b64url(fixtureInfoBox.tag) + "." + b64url(fixtureInfoBox.ciphertext)
            let zcodeRecord = ["oauth:bigmodel:access_token": fixtureV1, "oauth:bigmodel:user_info": fixtureInfo]
            try expect(CredStore.zcodeAccountEmail(record: zcodeRecord, secret: fixtureSecret) == "user@example.com", "ZCode email fixture unavailable")
            try expect(CredStore.zcodeAccountEmail(record: ["oauth:bigmodel:user_info": fixtureInfo], secret: fixtureSecret) == nil, "ZCode email accepted without login token")
            try expect(CredStore.zcodeAccountEmail(record: zcodeRecord, secret: "wrong") == nil, "ZCode email accepted without correct key")
            try expect(CredStore.decrypt(fixtureV1, secret: fixtureSecret) == "fixture-token", "v1 fixture failed")
            try expect(CredStore.decrypt(fixtureV1, secret: "wrong") == nil, "wrong v1 key accepted")

            // OAuth 历史身份证明决策矩阵（守卫镜像邮箱展示）：分区与 apiKey material 域隔离
            let identityInfoJSON = #"{"id":" fixture-acct-1 ","username":"User","displayName":"User","rawProfile":{"email":"User@Example.com"}}"#
            let identityInfoBox = try AES.GCM.seal(Data(identityInfoJSON.utf8), using: fixtureKey)
            let identityInfo = "enc:v1:" + b64url(Data(identityInfoBox.nonce)) + "." + b64url(identityInfoBox.tag) + "." + b64url(identityInfoBox.ciphertext)
            let identityRecord = ["oauth:bigmodel:access_token": fixtureV1, "oauth:bigmodel:user_info": identityInfo]
            try expect(CredStore.oauthHistoryIdentity(record: identityRecord, secret: fixtureSecret) == "fixture-acct-1", "OAuth 身份取 user_info 顶层 id（含去空白）")
            try expect(CredStore.oauthHistoryIdentity(record: ["oauth:bigmodel:user_info": identityInfo], secret: fixtureSecret) == nil, "无 access_token 时身份不可证")
            try expect(CredStore.oauthHistoryIdentity(record: identityRecord, secret: "wrong") == nil, "解密失败身份不可证")
            let noIdBox = try AES.GCM.seal(Data(#"{"username":"User"}"#.utf8), using: fixtureKey)
            let noIdInfo = "enc:v1:" + b64url(Data(noIdBox.nonce)) + "." + b64url(noIdBox.tag) + "." + b64url(noIdBox.ciphertext)
            try expect(CredStore.oauthHistoryIdentity(record: ["oauth:bigmodel:access_token": fixtureV1, "oauth:bigmodel:user_info": noIdInfo], secret: fixtureSecret) == nil, "user_info 无 id 时身份不可证")
            let candidateRecord = identityRecord.merging(["bigmodel:api-key:coding-plan:x": fixtureV1]) { current, _ in current }
            try expect(CredStore.oauthHistoryIdentity(record: candidateRecord, secret: fixtureSecret) == nil, "存在 api-key 候选时身份不可证")
            let identityTyped = CredStore.resolvePlanCredentialTyped(record: identityRecord, secret: fixtureSecret)
            try expect(identityTyped.mode == .oauth && identityTyped.oauthHistoryIdentity == "fixture-acct-1", "Typed credential 携带 OAuth 身份")

            // zai_cn 键族（2026-11-24 ZCode 登录体系迁移）：旧 bigmodel 键缺席时回退 zai_cn，旧文件不回归
            let zaiTokenRecord = ["oauth:zai_cn:access_token": fixtureV1, "oauth:zai_cn:user_info": fixtureInfo]
            // zai_cn 键族（2026-11-24 ZCode 登录体系迁移）：上游 v1.6.3 起定性 zai token 不作
            // bigmodel monitor/reset 凭证（候选链 api-key > bigmodel 直连 > linked_bigmodel），
            // 纯 zai_cn 记录报缺失；键族判定（monitorHost）仍保留供 z.ai 平台将来接通
            try expect(CredStore.resolvePlanCredential(record: zaiTokenRecord, secret: fixtureSecret).error == CredStore.missingPlanMessage, "纯 zai_cn 不作 bigmodel monitor 凭证（上游语义）")
            try expect(CredStore.zcodeAccountEmail(record: zaiTokenRecord, secret: fixtureSecret) == nil, "zai_cn user_info 不作邮箱源（上游语义）")
            let zaiIdentityRecord = ["oauth:zai_cn:access_token": fixtureV1, "oauth:zai_cn:user_info": identityInfo]
            try expect(CredStore.oauthHistoryIdentity(record: zaiIdentityRecord, secret: fixtureSecret) == nil, "纯 zai_cn 无可证历史身份（上游语义）")
            let zaiReset = CredStore.resolveResetCredential(record: ["zcodejwttoken": fixtureV1, "oauth:zai_cn:access_token": fixtureV1], secret: fixtureSecret)
            try expect(zaiReset.tokens == nil, "重置卡凭证不做 zai_cn 回退（上游语义）")
            // 旧键优先：两族并存时 bigmodel 胜出（zai_cn 候选即使损坏也不干扰）
            let bothRecord = ["oauth:bigmodel:access_token": fixtureV1,
                              "oauth:zai_cn:access_token": "enc:v2:os:deadbeefdeadbeefdeadbeef:notbase64!"]
            try expect(CredStore.resolvePlanCredential(record: bothRecord, secret: fixtureSecret).key == "fixture-token", "并存时旧键优先")
            try expect(CredStore.resolvePlanCredential(record: [:], secret: fixtureSecret).error == CredStore.missingPlanMessage, "两族全缺报「未找到或无法读取」")
            // 监控 host 按键族选择：zai_cn → api.z.ai，bigmodel/裸 key → open.bigmodel.cn（官方插件同款口径）
            try expect(CredStore.monitorHost(record: zaiTokenRecord) == CredStore.zaiMonitorHost, "zai_cn 键族走 api.z.ai")
            try expect(CredStore.monitorHost(record: identityRecord) == CredStore.bigmodelMonitorHost, "bigmodel 键族走 open.bigmodel.cn")
            try expect(CredStore.monitorHost(record: [:]) == CredStore.bigmodelMonitorHost, "无 OAuth 记录默认 bigmodel")
            try expect(CredStore.monitorHost(record: bothRecord) == CredStore.bigmodelMonitorHost, "并存时旧键优先选 host")
            // linked_bigmodel（zai_cn 统一登录后中国版挂靠凭证）：加密 JSON 内嵌 accessToken，走 bigmodel host
            let linkedJSON = #"{"userId":"fixture-acct-1","customerId":"cust-1","accessToken":"fixture-token"}"#
            let linkedBox = try AES.GCM.seal(Data(linkedJSON.utf8), using: fixtureKey)
            let linkedEnc = "enc:v1:" + b64url(Data(linkedBox.nonce)) + "." + b64url(linkedBox.tag) + "." + b64url(linkedBox.ciphertext)
            let linkedRecord = ["oauth:zai_cn:access_token": fixtureV1, "oauth:linked_bigmodel": linkedEnc]
            try expect(CredStore.resolvePlanCredential(record: linkedRecord, secret: fixtureSecret).key == "fixture-token", "linked_bigmodel 内嵌 token 充当监控凭证")
            try expect(CredStore.monitorHost(record: linkedRecord) == CredStore.bigmodelMonitorHost, "linked_bigmodel 走 bigmodel host")
            try expect(CredStore.resolvePlanCredential(record: ["oauth:linked_bigmodel": linkedEnc], secret: "wrong").error == CredStore.missingPlanMessage, "linked 解密失败降级报缺失")
            let linkedNoToken = #"{"userId":"u","customerId":"c"}"#
            let linkedNoTokenBox = try AES.GCM.seal(Data(linkedNoToken.utf8), using: fixtureKey)
            let linkedNoTokenEnc = "enc:v1:" + b64url(Data(linkedNoTokenBox.nonce)) + "." + b64url(linkedNoTokenBox.tag) + "." + b64url(linkedNoTokenBox.ciphertext)
            try expect(CredStore.resolvePlanCredential(record: ["oauth:linked_bigmodel": linkedNoTokenEnc], secret: fixtureSecret).error == CredStore.missingPlanMessage, "linked 无 accessToken 视为缺失")
            try expect(identityTyped.context?.partition == GLMQuotaHistoryContext.oauth(userInfoId: "fixture-acct-1").partition, "context 走 oauth 分区工厂")
            try expect(GLMQuotaHistoryContext.oauth(userInfoId: "fixture-acct-1").partition != GLMQuotaHistoryContext.apiKey("fixture-acct-1").partition, "oauth 与 apiKey material 域隔离")
            try expect(GLMQuotaHistoryContext.oauth(userInfoId: "fixture-acct-1") == GLMQuotaHistoryContext.oauth(userInfoId: "fixture-acct-1"), "同 id 分区稳定（token 轮换不碎裂）")
            var savedFixture = "old"
            var calls = 0
            let saveFixture: (String) -> Bool = { candidate in calls += 1; savedFixture = candidate; return true }
            let invalidOutcome = GLMPlanConnection.commit(UsageData(), key: "new", save: saveFixture)
            try expect(invalidOutcome == .invalid && calls == 0 && savedFixture == "old", "invalid key changed saved key")
            let validQuota = Fetcher.parseQuota(["limits": [
                ["type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 10, "currentValue": 1, "remaining": 9, "percentage": 10],
                ["type": "CREDIT_LIMIT", "unit": 6, "number": 1, "usage": 10, "currentValue": 1, "remaining": 9, "percentage": 10]
            ]], error: nil, now: Date())
            if validQuota.fiveHour != nil && validQuota.week != nil {
                try expect(GLMPlanConnection.commit(validQuota, key: "new", save: { _ in false }) == .saveFailed && savedFixture == "old", "failed save changed saved key")
                try expect(GLMPlanConnection.commit(validQuota, key: "new", save: saveFixture) == .connected && savedFixture == "new", "verified key not saved")
            } else { throw Failure(description: "quota connection fixture invalid") }
            let syntheticURL = "https://example.invalid/test"
            try expect(Fetcher.authRequest(syntheticURL, apiKey: "fixture", rawKey: true)?.value(forHTTPHeaderField: "Authorization") == "fixture", "saved key monitor header changed")
            try expect(Fetcher.authRequest(syntheticURL, apiKey: "fixture")?.value(forHTTPHeaderField: "Authorization") == "Bearer fixture", "legacy header changed")
            // v2 os 解密（2026-11-11 ZCode 自动迁移的新凭据格式，密钥托管 login keychain）：
            // 全部走注入密钥的纯函数路径，不触真实 keychain。
            let v2Key = Data((0..<32).map { UInt8($0) })
            let v2Box = try AES.GCM.seal(Data("fixture-token".utf8), using: SymmetricKey(data: v2Key))
            let fixtureV2OS = "enc:v2:os:" + CredStore.sha256HexPrefix(v2Key, 24) + ":"
                + b64url(Data(v2Box.nonce)) + "." + b64url(v2Box.tag) + "." + b64url(v2Box.ciphertext)
            try expect(CredStore.decryptV2OS(fixtureV2OS, osKey: v2Key) == "fixture-token", "v2 os roundtrip failed")
            try expect(CredStore.decryptV2OS(fixtureV2OS, osKey: Data((1..<33).map { UInt8($0) })) == nil, "wrong v2 os key accepted")
            try expect(CredStore.decryptV2OS("enc:v2:os:deadbeef:nonsense.nonsense.nonsense", osKey: v2Key) == nil, "bad v2 digest accepted")
            try expect(CredStore.decrypt("enc:v2:os:fixture:opaque", systemKey: Data()) == nil, "v2 malformed must fail")
            let v2InfoBox = try AES.GCM.seal(Data(userEmailJSON.utf8), using: SymmetricKey(data: v2Key))
            let v2Info = "enc:v2:os:" + CredStore.sha256HexPrefix(v2Key, 24) + ":"
                + b64url(Data(v2InfoBox.nonce)) + "." + b64url(v2InfoBox.tag) + "." + b64url(v2InfoBox.ciphertext)
            let zcodeV2Record = ["oauth:bigmodel:access_token": fixtureV2OS, "oauth:bigmodel:user_info": v2Info]
            try expect(CredStore.zcodeAccountEmail(record: zcodeV2Record, systemKey: v2Key) == "user@example.com", "v2 ZCode email unavailable")
            try expect(CredStore.zcodeAccountEmail(record: zcodeV2Record, systemKey: Data(repeating: 9, count: 32)) == nil, "v2 email accepted wrong key")
            let fixtureV2 = ["oauth:bigmodel:access_token": fixtureV2OS, "zcodejwttoken": fixtureV2OS]
            try expect(CredStore.resolvePlanCredentialTyped(record: fixtureV2, systemKey: v2Key).mode == .oauth,
                       "OAuth credential source incorrectly persisted")
            let typedAPIRecord = ["coding-plan:api-key:bigmodel": fixtureV2OS, "oauth:bigmodel:access_token": fixtureV2OS]
            try expect(CredStore.resolvePlanCredentialTyped(record: typedAPIRecord, systemKey: v2Key).mode == .apiKey,
                       "API candidate source incorrectly treated as OAuth")
            let upgradedPlan = CredStore.resolvePlanCredential(record: fixtureV2, systemKey: v2Key)
            try expect(upgradedPlan.key == "fixture-token", "v2 os plan credential failed")
            let upgradedReset = CredStore.resolveResetCredential(record: fixtureV2, systemKey: v2Key)
            try expect(upgradedReset.tokens?.jwt == "fixture-token" && upgradedReset.tokens?.maas == "fixture-token", "v2 os reset credential failed")
            let opaqueV2 = ["oauth:bigmodel:access_token": "enc:v2:os:fixture:opaque", "zcodejwttoken": "enc:v2:os:fixture:opaque"]
            // 已授权仍解不开（ZCode 再改格式）→ 升级提示；密钥未授权 → 待授权提示
            try expect(CredStore.resolvePlanCredential(record: opaqueV2, systemKey: Data()).error == CredStore.newCredentialMessage, "v2 plan status missing")
            try expect(CredStore.resolveResetCredential(record: opaqueV2, systemKey: Data()).error == CredStore.newCredentialMessage, "v2 reset status missing")
            try expect(CredStore.v2FailureMessage(systemKey: nil) == CredStore.v2LockedMessage, "v2 locked classification wrong")
            try expect(CredStore.v2FailureMessage(systemKey: Data()) == CredStore.newCredentialMessage, "v2 upgraded classification wrong")
            try expect(CredStore.resolvePlanCredential(envValue: "fixture-api-key", record: fixtureV2).key == "fixture-api-key", "API override lost")
            let legacy = ["oauth:bigmodel:access_token": fixtureV1, "zcodejwttoken": fixtureV1]
            try expect(CredStore.resolvePlanCredential(record: legacy, secret: fixtureSecret).key == "fixture-token", "legacy OAuth fallback failed")
            try expect(CredStore.resolveResetCredential(record: legacy, secret: fixtureSecret).tokens?.jwt == "fixture-token", "legacy reset credential failed")
            try expect(CredStore.resolvePlanCredential(record: [:]).error != CredStore.newCredentialMessage, "missing credential misclassified")
            try expect(CredStore.resolvePlanCredential(record: ["oauth:bigmodel:user_info": "enc:v2:os:fixture:opaque"]).error != CredStore.newCredentialMessage, "unrelated v2 misclassified")
            try expect(CredStore.resolvePlanCredential(record: ["coding-plan:api-key": "enc:v2:env:fixture:opaque"]).error == CredStore.newCredentialMessage, "v2 env not detected")
            let mixed = ["coding-plan:api-key:bigmodel": "enc:v2:os:fixture:opaque", "coding-plan:api-key:zai": fixtureV1, "oauth:bigmodel:access_token": fixtureV1]
            let mixedPlan = CredStore.resolvePlanCredential(record: mixed, secret: fixtureSecret, systemKey: Data())
            try expect(mixedPlan.key == nil && mixedPlan.error == CredStore.newCredentialMessage, "v2 account silently fell back")
            let preferredLegacy = ["coding-plan:api-key:bigmodel": fixtureV1, "coding-plan:api-key:zai": "enc:v2:os:fixture:opaque"]
            try expect(CredStore.resolvePlanCredential(record: preferredLegacy, secret: fixtureSecret).key == "fixture-token", "lower-priority v2 hid usable legacy API key")

            // ZCode 4.0 zai_cn 关联 BigModel（oauth:linked_bigmodel）全路径离线自测：
            // 覆盖纯函数解析、enc:v1/enc:v2:os 凭据与重置卡解析、customerId 隔离、错误分类、
            // 禁止高优先级静默降级、以及不从 oauth:zai_cn:user_info 误读邮箱。
            func sealV1(_ plain: String) throws -> String {
                let box = try AES.GCM.seal(Data(plain.utf8), using: fixtureKey)
                return "enc:v1:" + b64url(Data(box.nonce)) + "." + b64url(box.tag) + "." + b64url(box.ciphertext)
            }
            func sealV2OS(_ plain: String) throws -> String {
                let box = try AES.GCM.seal(Data(plain.utf8), using: SymmetricKey(data: v2Key))
                return "enc:v2:os:" + CredStore.sha256HexPrefix(v2Key, 24) + ":"
                    + b64url(Data(box.nonce)) + "." + b64url(box.tag) + "." + b64url(box.ciphertext)
            }
            // 纯函数解析边界
            try expect(GLMLinkedBigModel.parse(#"{"userId":"u1","customerId":" cust-42 ","accessToken":" bm-tok-1 "}"#)
                       == GLMLinkedBigModelPayload(accessToken: "bm-tok-1", customerId: "cust-42"), "linked_bigmodel parse normal failed")
            try expect(GLMLinkedBigModel.parse(#"{"userId":"u1","accessToken":"bm-tok-2"}"#)
                       == GLMLinkedBigModelPayload(accessToken: "bm-tok-2", customerId: nil), "linked_bigmodel missing customerId failed")
            try expect(GLMLinkedBigModel.parse(#"{"customerId":"   ","accessToken":"bm-tok-3"}"#)
                       == GLMLinkedBigModelPayload(accessToken: "bm-tok-3", customerId: nil), "linked_bigmodel blank customerId must be nil")
            try expect(GLMLinkedBigModel.parse(#"{"customerId":"cust-42","accessToken":"   "}"#) == nil, "linked_bigmodel blank accessToken must fail")
            try expect(GLMLinkedBigModel.parse(#"{"customerId":"cust-42"}"#) == nil, "linked_bigmodel missing accessToken must fail")
            try expect(GLMLinkedBigModel.parse(#"{"customerId":"cust-42","accessToken":"tok with space"}"#) == nil, "linked_bigmodel inner space accessToken must fail")
            try expect(GLMLinkedBigModel.parse("{\"customerId\":\"cust-42\",\"accessToken\":\"tok\\nline\"}") == nil, "linked_bigmodel inner newline accessToken must fail")
            try expect(GLMLinkedBigModel.parse(#"{"customerId":"cust-42","accessToken":12345}"#) == nil, "linked_bigmodel numeric accessToken must fail")
            try expect(GLMLinkedBigModel.parse(#"{"customerId":12345,"accessToken":"bm-tok-numcust"}"#)
                       == GLMLinkedBigModelPayload(accessToken: "bm-tok-numcust", customerId: nil), "linked_bigmodel numeric customerId must be ignored")
            try expect(GLMLinkedBigModel.parse(#"["not-an-object"]"#) == nil, "linked_bigmodel non-object JSON must fail")
            try expect(GLMLinkedBigModel.parse("not-json") == nil, "linked_bigmodel invalid JSON must fail")

            let linkedJSONWithCust = #"{"userId":"zai-u1","customerId":"cust-linked-1","accessToken":"linked-bm-token"}"#
            let linkedJSONNoCust = #"{"userId":"zai-u1","accessToken":"linked-bm-token-nocust"}"#
            let linkedV1 = try sealV1(linkedJSONWithCust)
            let linkedV1NoCust = try sealV1(linkedJSONNoCust)
            let linkedV2OS = try sealV2OS(linkedJSONWithCust)
            let linkedV2InvalidJSON = try sealV2OS("{broken-json")
            let linkedV2EmptyToken = try sealV2OS(#"{"customerId":"cust-1","accessToken":"  "}"#)
            let zaiUserInfoV1 = try sealV1(userEmailJSON)
            let jwtV1 = try sealV1("linked-jwt-token")
            let jwtV2OS = try sealV2OS("linked-jwt-v2")

            // enc:v1 正常解析 + customerId 同源身份 + 重置卡 + 不误读 zai_cn 邮箱
            let linkedRecordV1: [String: String] = [
                GLMLinkedBigModel.credentialKey: linkedV1,
                "zcodejwttoken": jwtV1,
                "oauth:zai_cn:access_token": fixtureV1,
                "oauth:zai_cn:user_info": zaiUserInfoV1
            ]
            let linkedTypedV1 = CredStore.resolvePlanCredentialTyped(record: linkedRecordV1, secret: fixtureSecret)
            try expect(linkedTypedV1.key == "linked-bm-token" && linkedTypedV1.error.isEmpty && linkedTypedV1.mode == .oauth
                       && linkedTypedV1.isLinkedOAuth && linkedTypedV1.oauthHistoryIdentity == "cust-linked-1", "linked_bigmodel v1 typed resolve failed")
            try expect(linkedTypedV1.context == GLMQuotaHistoryContext.oauthLinked(customerId: "cust-linked-1"),
                       "linked_bigmodel customerId partition must use isolated oauthLinked domain")
            try expect(GLMQuotaHistoryContext.oauthLinked(customerId: "cust-linked-1").partition != GLMQuotaHistoryContext.oauth(userInfoId: "cust-linked-1").partition,
                       "oauthLinked customerId partition must be isolated from direct oauth userInfoId")
            try expect(GLMQuotaHistoryContext.oauthLinked(customerId: "cust-linked-1").partition != GLMQuotaHistoryContext.apiKey("cust-linked-1").partition,
                       "oauthLinked customerId partition must be isolated from apiKey")
            try expect(CredStore.oauthHistoryIdentity(record: linkedRecordV1, secret: fixtureSecret) == "cust-linked-1",
                       "oauthHistoryIdentity linked_bigmodel customerId mismatch")
            let linkedResetV1 = CredStore.resolveResetCredential(record: linkedRecordV1, secret: fixtureSecret)
            try expect(linkedResetV1.tokens?.jwt == "linked-jwt-token" && linkedResetV1.tokens?.maas == "linked-bm-token" && linkedResetV1.error.isEmpty,
                       "linked_bigmodel v1 reset credential failed")
            try expect(linkedTypedV1.context?.mayAttributeReset(planCredential: "linked-bm-token", resetCredential: "linked-bm-token") == true,
                       "linked_bigmodel same-token reset must be attributable")
            try expect(linkedTypedV1.context?.mayAttributeReset(planCredential: "linked-bm-token-rotated", resetCredential: "linked-bm-token") == false,
                       "linked_bigmodel rotated token reset must not be attributable")
            try expect(GLMQuotaHistoryContext.apiKey("sk-key").mayAttributeReset(planCredential: "sk-key", resetCredential: "linked-bm-token") == false,
                       "apiKey plan must never attribute linked_bigmodel reset card")
            try expect(GLMQuotaHistoryContext.apiKey("linked-bm-token").mayAttributeReset(planCredential: "linked-bm-token", resetCredential: "linked-bm-token") == false,
                       "apiKey mode must never attribute reset even with identical token")
            try expect(CredStore.zcodeAccountEmail(record: linkedRecordV1, secret: fixtureSecret) == nil,
                       "zai_cn user_info must never be misread as BigModel email")

            // customerId 缺失时退回本进程会话历史（partition == nil）
            let linkedTypedNoCust = CredStore.resolvePlanCredentialTyped(record: [GLMLinkedBigModel.credentialKey: linkedV1NoCust], secret: fixtureSecret)
            try expect(linkedTypedNoCust.key == "linked-bm-token-nocust" && linkedTypedNoCust.mode == .oauth
                       && linkedTypedNoCust.oauthHistoryIdentity == nil && linkedTypedNoCust.context == .oauth
                       && linkedTypedNoCust.context?.partition == nil, "linked_bigmodel missing customerId must fall back to session history")

            // enc:v2:os 注入 systemKey 正常解析与重置卡解析
            let linkedRecordV2: [String: String] = [GLMLinkedBigModel.credentialKey: linkedV2OS, "zcodejwttoken": jwtV2OS]
            let linkedTypedV2 = CredStore.resolvePlanCredentialTyped(record: linkedRecordV2, systemKey: v2Key)
            try expect(linkedTypedV2.key == "linked-bm-token" && linkedTypedV2.mode == .oauth && linkedTypedV2.oauthHistoryIdentity == "cust-linked-1",
                       "linked_bigmodel v2 os typed resolve failed")
            let linkedResetV2 = CredStore.resolveResetCredential(record: linkedRecordV2, systemKey: v2Key)
            try expect(linkedResetV2.tokens?.jwt == "linked-jwt-v2" && linkedResetV2.tokens?.maas == "linked-bm-token",
                       "linked_bigmodel v2 os reset credential failed")

            // 错误分类：enc:v2:env:、enc:v2:os: 未授权、已解锁仍失败、非法 JSON、空 accessToken
            try expect(CredStore.resolvePlanCredential(record: [GLMLinkedBigModel.credentialKey: "enc:v2:env:fixture:opaque"]).error == CredStore.newCredentialMessage,
                       "linked_bigmodel v2 env not classified")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV1, GLMLinkedBigModel.credentialKey: "enc:v2:env:fixture:opaque"], secret: fixtureSecret).error == CredStore.newCredentialMessage,
                       "linked_bigmodel reset v2 env not classified")
            try expect(CredStore.resolvePlanCredential(record: [GLMLinkedBigModel.credentialKey: "enc:v2:os:fixture:opaque"], systemKey: nil).error == CredStore.v2LockedMessage,
                       "linked_bigmodel v2 locked not classified")
            try expect(CredStore.resolvePlanCredential(record: [GLMLinkedBigModel.credentialKey: "enc:v2:os:fixture:opaque"], systemKey: Data()).error == CredStore.newCredentialMessage,
                       "linked_bigmodel v2 unlocked-but-failed not classified")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV2OS, GLMLinkedBigModel.credentialKey: "enc:v2:os:fixture:opaque"], systemKey: nil).error == CredStore.v2LockedMessage,
                       "linked_bigmodel reset v2 locked not classified")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV2OS, GLMLinkedBigModel.credentialKey: "enc:v2:os:fixture:opaque"], systemKey: Data()).error == CredStore.newCredentialMessage,
                       "linked_bigmodel reset v2 unlocked-but-failed not classified")
            // enc:v2:os 解密成功但 JSON 非法或 accessToken 为空 → missingPlanMessage / 登录凭证不可读（不得误报 v2 锁定/格式升级）
            try expect(CredStore.resolvePlanCredential(record: [GLMLinkedBigModel.credentialKey: linkedV2InvalidJSON], systemKey: v2Key).error == CredStore.missingPlanMessage,
                       "linked_bigmodel invalid JSON misclassified")
            try expect(CredStore.resolvePlanCredential(record: [GLMLinkedBigModel.credentialKey: linkedV2EmptyToken], systemKey: v2Key).error == CredStore.missingPlanMessage,
                       "linked_bigmodel empty accessToken misclassified")
            let resetBadJSON = CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV2OS, GLMLinkedBigModel.credentialKey: linkedV2InvalidJSON], systemKey: v2Key)
            try expect(resetBadJSON.tokens == nil && resetBadJSON.error != CredStore.v2LockedMessage && resetBadJSON.error != CredStore.newCredentialMessage,
                       "linked_bigmodel reset invalid JSON misclassified as v2 failure")
            let resetEmptyTok = CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV2OS, GLMLinkedBigModel.credentialKey: linkedV2EmptyToken], systemKey: v2Key)
            try expect(resetEmptyTok.tokens == nil && resetEmptyTok.error != CredStore.v2LockedMessage && resetEmptyTok.error != CredStore.newCredentialMessage,
                       "linked_bigmodel reset empty accessToken misclassified as v2 failure")

            // 优先级与禁止静默降级：高优先级存在且为 enc:v2: 未授权或 env 时，绝不降级读 oauth:linked_bigmodel
            let directOverLinked = ["oauth:bigmodel:access_token": fixtureV1, GLMLinkedBigModel.credentialKey: linkedV1]
            try expect(CredStore.resolvePlanCredential(record: directOverLinked, secret: fixtureSecret).key == "fixture-token",
                       "oauth:bigmodel:access_token must take priority over linked_bigmodel")
            let lockedDirectOverLinked = ["oauth:bigmodel:access_token": "enc:v2:os:fixture:opaque", GLMLinkedBigModel.credentialKey: linkedV1]
            try expect(CredStore.resolvePlanCredential(record: lockedDirectOverLinked, secret: fixtureSecret, systemKey: nil).error == CredStore.v2LockedMessage,
                       "locked oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV1, "oauth:bigmodel:access_token": "enc:v2:os:fixture:opaque", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret, systemKey: nil).error == CredStore.v2LockedMessage,
                       "locked reset oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            try expect(CredStore.oauthHistoryIdentity(record: lockedDirectOverLinked, secret: fixtureSecret, systemKey: nil) == nil,
                       "locked oauth:bigmodel:access_token leaked linked_bigmodel identity")
            let lockedApiOverLinked = ["coding-plan:api-key:bigmodel": "enc:v2:os:fixture:opaque", GLMLinkedBigModel.credentialKey: linkedV1]
            try expect(CredStore.resolvePlanCredential(record: lockedApiOverLinked, secret: fixtureSecret, systemKey: nil).error == CredStore.v2LockedMessage,
                       "locked preferredApiKey silently fell back to linked_bigmodel")
            let envDirectOverLinked = ["oauth:bigmodel:access_token": "enc:v2:env:fixture:opaque", GLMLinkedBigModel.credentialKey: linkedV1]
            try expect(CredStore.resolvePlanCredential(record: envDirectOverLinked, secret: fixtureSecret).error == CredStore.newCredentialMessage,
                       "v2 env oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            // 高优先级存在损坏 enc:v1: 或纯空白字符串时绝不降级到 oauth:linked_bigmodel
            try expect(CredStore.resolvePlanCredential(record: ["coding-plan:api-key:bigmodel": "enc:v1:broken", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret).error == CredStore.missingPlanMessage,
                       "corrupted v1 preferredApiKey silently fell back to linked_bigmodel")
            try expect(CredStore.resolvePlanCredential(record: ["oauth:bigmodel:access_token": "enc:v1:broken", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret).error == CredStore.missingPlanMessage,
                       "corrupted v1 oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            try expect(CredStore.resolvePlanCredential(record: ["oauth:bigmodel:access_token": "   ", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret).error == CredStore.missingPlanMessage,
                       "whitespace oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV1, "oauth:bigmodel:access_token": "enc:v1:broken", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret).tokens == nil,
                       "corrupted v1 reset oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV1, "oauth:bigmodel:access_token": "   ", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret).tokens == nil,
                       "whitespace reset oauth:bigmodel:access_token silently fell back to linked_bigmodel")
            // resolveResetCredential 单边 enc:v2:os: 未授权 + 另一边 enc:v1: 正常
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": "enc:v2:os:fixture:opaque", GLMLinkedBigModel.credentialKey: linkedV1], secret: fixtureSecret, systemKey: nil).error == CredStore.v2LockedMessage,
                       "reset jwt v2 locked + linked v1 ok must report v2LockedMessage")
            try expect(CredStore.resolveResetCredential(record: ["zcodejwttoken": jwtV1, GLMLinkedBigModel.credentialKey: "enc:v2:os:fixture:opaque"], secret: fixtureSecret, systemKey: nil).error == CredStore.v2LockedMessage,
                       "reset jwt v1 ok + linked v2 locked must report v2LockedMessage")

            try expect(CredStore.resolveAccountEmail(envValue: "sk-key", credentialKeyCandidates: 0,
                       oauthAccessToken: "token", userInfoJSON: userEmailJSON) == nil,
                       "env key override still allowed email")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 1,
                       oauthAccessToken: "token", userInfoJSON: userEmailJSON) == nil,
                       "single api-key candidate was treated as same account")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 3,
                       oauthAccessToken: "token", userInfoJSON: userEmailJSON) == nil,
                       "multiple api-key candidates were treated as same account")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 0,
                       oauthAccessToken: nil, userInfoJSON: userEmailJSON) == nil,
                       "missing oauth token allowed email")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 0,
                       oauthAccessToken: "  ", userInfoJSON: userEmailJSON) == nil,
                       "blank oauth token allowed email")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 0,
                       oauthAccessToken: "token", userInfoJSON: nil) == nil,
                       "missing user_info allowed email")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 0,
                       oauthAccessToken: "token", userInfoJSON: userNameLikeJSON) == nil,
                       "username fallback email accepted without schema evidence")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 0,
                       oauthAccessToken: "token", userInfoJSON: topLevelEmailJSON) == nil,
                       "top-level email accepted without schema evidence")
            try expect(CredStore.resolveAccountEmail(envValue: nil, credentialKeyCandidates: 0,
                       oauthAccessToken: "token", userInfoJSON: userEmailJSON) == "user@example.com",
                       "pure oauth fallback with rawProfile.email wrongly hidden")
            try expect(CredStore.resolveAccountEmail(envValue: "", credentialKeyCandidates: 0,
                       oauthAccessToken: "token", userInfoJSON: userEmailJSON) == "user@example.com",
                       "blank env value wrongly treated as override")

            // 头部邮箱格式校验（读取路径不可得即整行隐藏，不在离线测试触碰真实凭据）
            try expect(CredStore.isValidEmail("user@example.com"), "valid email rejected")
            try expect(!CredStore.isValidEmail("not-an-email"), "invalid email accepted")
            try expect(!CredStore.isValidEmail("a@b"), "tld-less email accepted")
            try expect(!CredStore.isValidEmail("has space@example.com"), "spaced email accepted")
            try expect(!CredStore.isValidEmail(String(repeating: "a", count: 250) + "@example.com"),
                       "over-length email accepted")

            // 开机自启决策矩阵（纯函数；偏好写入/删除在所有分支无条件执行，
            // 动作只由「是否已加载 + 身份是否匹配」分流）：临时构造，不碰真实 plist
            for plistExists in [false, true] {
                let stateUnloaded = GLMLaunchAgent.MachineState(plistExists: plistExists, jobLoaded: false, jobMatches: false)
                try expect(GLMLaunchAgent.decide(wantEnabled: true, state: stateUnloaded) == .writeAndBootstrap,
                           "ON + 未加载必须走 bootstrap 方向受控重启")
                try expect(GLMLaunchAgent.decide(wantEnabled: false, state: stateUnloaded) == .removeOnly,
                           "OFF + 未加载只删偏好不重启")
                for jobMatches in [false, true] {
                    let stateLoaded = GLMLaunchAgent.MachineState(plistExists: plistExists, jobLoaded: true, jobMatches: jobMatches)
                    try expect(GLMLaunchAgent.decide(wantEnabled: true, state: stateLoaded) == (jobMatches ? .writeSynced : .writeForeignConflict),
                               "ON + 已加载必须按身份分流")
                    try expect(GLMLaunchAgent.decide(wantEnabled: false, state: stateLoaded) == (jobMatches ? .removeAndRelaunch : .removeForeignConflict),
                               "OFF + 已加载必须按身份分流")
                }
            }
            try expect(GLMLaunchAgent.Action.writeAndBootstrap.needsRestart && GLMLaunchAgent.Action.removeAndRelaunch.needsRestart,
                       "两个受控重启方向需要确认弹窗")
            try expect(!GLMLaunchAgent.Action.writeSynced.needsRestart && !GLMLaunchAgent.Action.removeOnly.needsRestart
                       && !GLMLaunchAgent.Action.writeForeignConflict.needsRestart && !GLMLaunchAgent.Action.removeForeignConflict.needsRestart,
                       "非重启方向不得弹确认框")
            try expect(GLMLaunchAgent.Action.writeForeignConflict.conflictsForeignJob
                       && GLMLaunchAgent.Action.removeForeignConflict.conflictsForeignJob
                       && !GLMLaunchAgent.Action.writeSynced.conflictsForeignJob,
                       "身份不匹配分支绝不碰 launchd")
            // 启动默认开启判定（2026-11-22）：显式关闭过的用户永不被静默重新开启
            try expect(GLMLaunchAgent.shouldAutoEnableOnLaunch(preview: false, explicitChoiceRecorded: false, plistExists: false),
                       "全新安装默认开启开机自启")
            try expect(!GLMLaunchAgent.shouldAutoEnableOnLaunch(preview: false, explicitChoiceRecorded: true, plistExists: false),
                       "显式关闭过不再自动开启")
            try expect(!GLMLaunchAgent.shouldAutoEnableOnLaunch(preview: false, explicitChoiceRecorded: false, plistExists: true),
                       "已有 plist 不重复写")
            try expect(!GLMLaunchAgent.shouldAutoEnableOnLaunch(preview: true, explicitChoiceRecorded: false, plistExists: false),
                       "preview 永不写生产偏好")
            // launchctl print 的 program 解析与身份比对判据（与 scripts/update.sh 同口径）
            let printedFixture = """
            com.local.glm-usage = {
            \tprogram = /Applications/GlmUsage.app/Contents/MacOS/GlmUsage
            \tstate = not running
            }
            """
            try expect(GLMLaunchAgent.parsePrintedProgram(printedFixture) == "/Applications/GlmUsage.app/Contents/MacOS/GlmUsage",
                       "launchctl print program 解析失真")
            try expect(GLMLaunchAgent.parsePrintedProgram("com.local.glm-usage = {\n\tstate = running\n}") == nil,
                       "缺 program 行必须归为未加载而非误匹配")
            // helper 脚本方向隔离：ON 只 bootstrap（失败 open 兜底），OFF 先 bootout 再 open
            let onScript = GLMLaunchAgent.helperScript(.bootstrap)
            try expect(onScript.contains("launchctl bootstrap") && onScript.contains("open -n \"$app\"")
                       && !onScript.contains("bootout") && onScript.contains("kill -0 \"$pid\""),
                       "ON 方向 helper 缺 bootstrap 或兜底拉回")
            let offScript = GLMLaunchAgent.helperScript(.bootoutThenOpen)
            try expect(offScript.contains("launchctl bootout") && offScript.contains("open -n \"$app\"")
                       && !offScript.contains("bootstrap") && offScript.contains("gui/$(id -u)/$label"),
                       "OFF 方向 helper 缺 bootout 或拉回")
            // plist 定义与历史版本/update.sh 恢复分支同款：RunAtLoad + KeepAlive 仅非正常退出复活；
            // 使用 PropertyListSerialization 结构化生成，路径含 XML 特殊字符亦必须合法可解析。
            let standardExec = "/tmp/fixture/GlmUsage.app/Contents/MacOS/GlmUsage"
            let fixturePlist = GLMLaunchAgent.plistContent(executablePath: standardExec)
            let parsedFixture = try PropertyListSerialization.propertyList(
                from: Data(fixturePlist.utf8), options: [], format: nil) as? [String: Any]
            let fixtureKeepAlive = parsedFixture?["KeepAlive"] as? [String: Any]
            try expect(parsedFixture?["Label"] as? String == GLMLaunchAgent.label
                       && (parsedFixture?["ProgramArguments"] as? [String]) == [standardExec]
                       && (parsedFixture?["RunAtLoad"] as? Bool) == true
                       && (fixtureKeepAlive?["SuccessfulExit"] as? Bool) == false
                       && fixturePlist.contains("<true/>") && fixturePlist.contains("<false/>"),
                       "LaunchAgent plist 定义漂移")
            let specialExec = "/tmp/Apps & <Test>/\"Glm\"'s/GlmUsage.app/Contents/MacOS/GlmUsage"
            let specialPlist = GLMLaunchAgent.plistContent(executablePath: specialExec)
            let parsedSpecial = try PropertyListSerialization.propertyList(
                from: Data(specialPlist.utf8), options: [], format: nil) as? [String: Any]
            try expect((parsedSpecial?["ProgramArguments"] as? [String]) == [specialExec]
                       && specialPlist.contains("&amp;") && specialPlist.contains("&lt;") && specialPlist.contains("&gt;"),
                       "LaunchAgent plist 未正确转义路径中的 XML 特殊字符")
            let specialPlistURL = root.appendingPathComponent("special-agent.plist")
            try specialPlist.write(to: specialPlistURL, atomically: true, encoding: .utf8)
            let lintProc = Process()
            lintProc.executableURL = URL(fileURLWithPath: "/usr/bin/plutil")
            lintProc.arguments = ["-lint", specialPlistURL.path]
            lintProc.standardOutput = FileHandle.nullDevice
            lintProc.standardError = FileHandle.nullDevice
            try lintProc.run()
            lintProc.waitUntilExit()
            try expect(lintProc.terminationStatus == 0, "含特殊字符路径的 LaunchAgent plist 未通过 plutil -lint")
            // helper 参数构造：传入 /Applications/GlmUsage.app 时 $6（pgrep -x 进程名）必须为 GlmUsage 而非 GlmUsage.app
            try expect(GLMLaunchAgent.processName(forAppPath: "/Applications/GlmUsage.app") == "GlmUsage"
                       && GLMLaunchAgent.processName(forAppPath: "/Applications/GlmUsage.app/Contents/MacOS/GlmUsage") == "GlmUsage",
                       "processName(forAppPath:) 未正确剥离 .app 后缀")
            let helperArgsDefault = GLMLaunchAgent.helperArguments(
                direction: .bootstrap, waitingPID: 12345, appPath: "/Applications/GlmUsage.app",
                plistPath: "/tmp/p.plist", resultLogPath: "/tmp/r.log", maxPolls: 50)
            try expect(helperArgsDefault.count == 10
                       && helperArgsDefault[3] == "12345"
                       && helperArgsDefault[5] == "/Applications/GlmUsage.app"
                       && helperArgsDefault[7] == GLMLaunchAgent.label
                       && helperArgsDefault[8] == "GlmUsage"
                       && helperArgsDefault[9] == "50",
                       "helperArguments 传入 .app 路径时 $6 必须为真实进程名 GlmUsage")
            let helperArgsExplicit = GLMLaunchAgent.helperArguments(
                direction: .bootoutThenOpen, waitingPID: 54321, appPath: "/Applications/GlmUsage.app",
                processName: "GlmUsage", plistPath: "/tmp/p.plist", resultLogPath: "/tmp/r.log", maxPolls: 25)
            try expect(helperArgsExplicit[8] == "GlmUsage" && helperArgsExplicit[9] == "25",
                       "helperArguments 显式进程名与轮询上限未透传")
            // 并发锁自测：GLMKeychainLock 互斥无死锁 + CredStore.savedKey 并发读写无竞争（先用假值占位，绝不触碰真实 Keychain）
            var activeKeychainSections = 0
            var keychainOverlapDetected = false
            DispatchQueue.concurrentPerform(iterations: 16) { idx in
                GLMKeychainLock.withUserInteractionAllowed(interactive: idx % 2 == 0) {
                    activeKeychainSections += 1
                    if activeKeychainSections > 1 { keychainOverlapDetected = true }
                    Thread.sleep(forTimeInterval: 0.001)
                    activeKeychainSections -= 1
                }
            }
            try expect(!keychainOverlapDetected && activeKeychainSections == 0,
                       "GLMKeychainLock must serialize concurrent interactive/non-interactive sections")
            do {
                defer { CredStore.resetSavedKeyCacheForTesting() }
                CredStore.useSavedKey("fixture-concurrent-key-0")
                var concurrentNeedsUnlockSeen = false
                let unlockFlagLock = NSLock()
                DispatchQueue.concurrentPerform(iterations: 32) { idx in
                    if idx % 2 == 0 {
                        CredStore.useSavedKey("fixture-concurrent-key-\(idx)")
                    } else {
                        _ = CredStore.isSavedKeyActive
                        if CredStore.savedKeyNeedsUnlock {
                            unlockFlagLock.lock(); concurrentNeedsUnlockSeen = true; unlockFlagLock.unlock()
                        }
                    }
                }
                try expect(!concurrentNeedsUnlockSeen, "CredStore.savedKey concurrent access corrupted state")
            }
            // UpdateProgressController 阶段识别：覆盖无 v 前缀 tag 下载行与 2/5..5/5 全阶段
            try expect(UpdateProgressController.phase(fromLog: "") == nil
                       && UpdateProgressController.phase(fromLog: "==> 1/5 查找并下载最新可安装 Release\n") == nil
                       && UpdateProgressController.phase(fromLog: "==> 1/5 查找\n==> 下载 1.2.3（https://example.invalid/GlmUsage.zip）\n") == .downloading
                       && UpdateProgressController.phase(fromLog: "==> 下载 v2.0.0（https://example.invalid/GlmUsage.zip）\n") == .downloading
                       && UpdateProgressController.phase(fromLog: "==> 下载 1.2.3\n==> 2/5 校验发布包\n") == .verifying
                       && UpdateProgressController.phase(fromLog: "==> 2/5\n==> 3/5 在安装位置旁暂存新版本\n") == .staging
                       && UpdateProgressController.phase(fromLog: "==> 3/5\n==> 4/5 停止并切换版本\n") == .installing
                       && UpdateProgressController.phase(fromLog: "==> 5/5 启动并检查新版本\n") == .installing,
                       "UpdateProgressController phase detection broke for unprefixed tags or stages")
            // helper 失败回执：已知标签映射提示、未知内容静默清除、消费即删除
            let receiptPath = root.appendingPathComponent("launch-helper-receipt").path
            try "bootstrap-failed\t2026-11-21 10:00:00\n".write(toFile: receiptPath, atomically: true, encoding: .utf8)
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptPath)?
                .contains("launchd 接管失败") == true, "bootstrap 失败回执未映射提示")
            try expect(!FileManager.default.fileExists(atPath: receiptPath), "回执消费后未删除（会重复提示）")
            try "unknown-garbage".write(toFile: receiptPath, atomically: true, encoding: .utf8)
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptPath) == nil, "未知回执内容不得冒充提示")
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptPath) == nil, "缺失回执必须静默")
            // helper 端到端离线驱动：PATH 前置 mock 的 launchctl/open，绝不触真实 LaunchAgent；
            // 三个场景覆盖 ON 成功（等待目标进程消失后再动作）、OFF 先 bootout 再 open、
            // ON 失败写回执并 open 兜底
            let mockBin = root.appendingPathComponent("helper-mockbin", isDirectory: true)
            try FileManager.default.createDirectory(at: mockBin, withIntermediateDirectories: true)
            let lcLogPath = root.appendingPathComponent("helper-launchctl.log")
            let receiptForHelper = root.appendingPathComponent("helper-receipt")
            let fakePlist = root.appendingPathComponent("fake-agent.plist")
            try GLMLaunchAgent.plistContent(executablePath: "/tmp/fixture/GlmUsage")
                .write(toFile: fakePlist.path, atomically: true, encoding: .utf8)
            func writeMock(_ name: String, fails: Bool) throws {
                let body = "#!/bin/sh\necho \"\(name) $*\" >> \"\(lcLogPath.path)\"\nexit \(fails ? 1 : 0)\n"
                let target = mockBin.appendingPathComponent(name)
                try body.write(to: target, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            }
            func runHelper(_ direction: GLMLaunchAgent.Direction, pid: Int32, bootstrapFails: Bool,
                           instanceFound: Bool = false, maxpolls: Int = 50) throws -> TimeInterval {
                try writeMock("launchctl", fails: bootstrapFails)
                try writeMock("open", fails: false)
                // pgrep mock：instanceFound=true 模拟「动作前仍有 GlmUsage 实例在跑」
                let pgrep = mockBin.appendingPathComponent("pgrep")
                try "#!/bin/sh\nexit \(instanceFound ? 0 : 1)\n".write(to: pgrep, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pgrep.path)
                try "".write(to: lcLogPath, atomically: true, encoding: .utf8)
                let helper = Process()
                helper.executableURL = URL(fileURLWithPath: "/bin/sh")
                helper.arguments = ["-c", GLMLaunchAgent.helperScript(direction), "self-test-helper",
                                    "\(pid)", fakePlist.path, "/tmp/fixture/GlmUsage.app",
                                    receiptForHelper.path, GLMLaunchAgent.label, "GlmUsage", "\(maxpolls)"]
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = mockBin.path + ":/usr/bin:/bin:/usr/sbin:/sbin"
                helper.environment = env
                helper.standardOutput = FileHandle.nullDevice
                helper.standardError = FileHandle.nullDevice
                let startedAt = Date()
                try helper.run()
                helper.waitUntilExit()
                return Date().timeIntervalSince(startedAt)
            }
            func lcLogLines() -> [String] {
                (try? String(contentsOfFile: lcLogPath.path, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
            }
            func receiptText() -> String? {
                let raw = try? String(contentsOfFile: receiptForHelper.path, encoding: .utf8)
                try? FileManager.default.removeItem(atPath: receiptForHelper.path)
                return raw
            }
            let sleeper = Process()
            sleeper.executableURL = URL(fileURLWithPath: "/bin/sh")
            sleeper.arguments = ["-c", "sleep 0.7"]
            try sleeper.run()
            let onElapsed = try runHelper(.bootstrap, pid: sleeper.processIdentifier, bootstrapFails: false)
            sleeper.waitUntilExit()
            try expect(onElapsed >= 0.9 && onElapsed < 15, "helper 必须等目标进程消失再动作（实测 \(onElapsed)s）")
            try expect(receiptText() == nil, "ON 成功不得写失败回执")
            try expect(lcLogLines().contains { $0.contains("bootstrap gui/\(getuid())") && $0.contains(fakePlist.path) },
                       "ON 方向未以真实 plist 路径 bootstrap")
            let _ = try runHelper(.bootoutThenOpen, pid: 999_999, bootstrapFails: false)
            try expect(!FileManager.default.fileExists(atPath: receiptForHelper.path), "OFF 成功不得写失败回执")
            try expect(lcLogLines().contains { $0.contains("bootout gui/\(getuid())/\(GLMLaunchAgent.label)") }
                       && lcLogLines().contains { $0.contains("open -n /tmp/fixture/GlmUsage.app") },
                       "OFF 方向缺 bootout 接管解除或 open 拉回")
            let failElapsed = try runHelper(.bootstrap, pid: 999_999, bootstrapFails: true)
            try expect(failElapsed < 10, "bootstrap 失败路径不得卡死")
            try expect(FileManager.default.fileExists(atPath: receiptForHelper.path), "bootstrap 失败必须写回执")
            try expect(lcLogLines().contains { $0.contains("open -n /tmp/fixture/GlmUsage.app") },
                       "bootstrap 失败必须 open 兜底拉回")
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptForHelper.path)?
                .contains("launchd 接管失败") == true, "兜底回执未映射提示")
            try expect(!FileManager.default.fileExists(atPath: receiptForHelper.path), "回执消费后必须删除")
            // 对抗审查 P1 修复红绿：实例守卫与等待超时——宁可放弃接管，不冒双实例叠死风险
            let _ = try runHelper(.bootstrap, pid: 999_999, bootstrapFails: false, instanceFound: true)
            try expect(!lcLogLines().contains { $0.contains("bootstrap") }
                       && !lcLogLines().contains { $0.contains("open -n") },
                       "实例守卫必须放弃 bootstrap 与兜底 open")
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptForHelper.path)?
                .contains("跳过接管动作") == true, "实例守卫必须写回执提示")
            let _ = try runHelper(.bootoutThenOpen, pid: 999_999, bootstrapFails: false, instanceFound: true)
            try expect(!lcLogLines().contains { $0.contains("bootout") }
                       && !lcLogLines().contains { $0.contains("open -n") },
                       "OFF 方向实例守卫必须放弃 bootout 与 open")
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptForHelper.path)?
                .contains("跳过接管动作") == true, "OFF 实例守卫必须写回执")
            let stubborn = Process()
            stubborn.executableURL = URL(fileURLWithPath: "/bin/sh")
            stubborn.arguments = ["-c", "sleep 5"]
            try stubborn.run()
            let timeoutElapsed = try runHelper(.bootstrap, pid: stubborn.processIdentifier,
                                               bootstrapFails: false, maxpolls: 3)
            stubborn.terminate(); stubborn.waitUntilExit()
            try expect(timeoutElapsed >= 0.4 && timeoutElapsed < 10, "超时分支应快速放弃（实测 \(timeoutElapsed)s）")
            try expect(!lcLogLines().contains { $0.contains("bootstrap") }, "等待超时不得执行 launchctl 动作")
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptForHelper.path)?
                .contains("退出超时") == true, "等待超时必须写回执提示")
            let _ = try runHelper(.bootstrap, pid: 999_999, bootstrapFails: true, instanceFound: true)
            try expect(!lcLogLines().contains { $0.contains("open -n") }, "实例已出现时不得 open 兜底")
            try expect(GLMLaunchAgent.consumeResultLog(path: receiptForHelper.path)?
                .contains("跳过接管动作") == true, "实例出现时的回执应为准确实例提示")

            // 悬停面板纯逻辑：几何判定（含边缘 inclusive 与桥区）、转换 token、点击决策、偏好默认值
            let hoverIcon = NSRect(x: 100, y: 760, width: 40, height: 24)
            let hoverPanel = NSRect(x: 100, y: 400, width: 320, height: 340)
            let hoverGeo = PanelHoverGeometry(statusItemFrame: hoverIcon, panelFrames: [hoverPanel])
            try expect(!hoverIcon.contains(NSPoint(x: hoverIcon.maxX, y: hoverIcon.maxY)),
                       "对照：NSRect.contains 为半开（右/上边缘不在内）")
            try expect(PanelHoverGeometry.containsInclusive(hoverIcon, NSPoint(x: hoverIcon.maxX, y: hoverIcon.maxY)),
                       "inclusive 判定必须含右/上边缘像素（菜单栏图标常在边缘悬停/点击）")
            try expect(hoverGeo.containsStatusItem(NSPoint(x: hoverIcon.minX, y: hoverIcon.minY)),
                       "图标判定含左/下边缘")
            try expect(!hoverGeo.containsStatusItem(NSPoint(x: hoverIcon.maxX + 1, y: hoverIcon.midY)),
                       "图标判定不外扩")
            try expect(hoverGeo.containsPanel(NSPoint(x: hoverPanel.maxX, y: hoverPanel.maxY)),
                       "面板判定含右/上边缘")
            try expect(hoverGeo.isWithinHoverArea(NSPoint(x: hoverIcon.midX, y: hoverPanel.maxY + 4)),
                       "图标-面板桥区计入保持区")
            try expect(!hoverGeo.isWithinHoverArea(NSPoint(x: hoverIcon.midX, y: hoverPanel.maxY + 10)),
                       "桥区外不保持（面板桥 8pt 与图标桥 8pt 之间的死区）")
            try expect(!hoverGeo.isWithinHoverArea(NSPoint(x: 0, y: 0)), "远离区域不保持")
            let hoverGeoNoPanel = PanelHoverGeometry(statusItemFrame: hoverIcon, panelFrames: [])
            try expect(hoverGeoNoPanel.isWithinHoverArea(NSPoint(x: hoverIcon.minX - 5, y: hoverIcon.midY)),
                       "无面板时图标周围桥区仍保持")
            try expect(!hoverGeoNoPanel.isWithinHoverArea(NSPoint(x: hoverIcon.minX - 20, y: hoverIcon.midY)),
                       "无面板时远离图标不保持")
            try expect(PanelHoverGeometry(statusItemFrame: nil, panelFrames: []).isWithinHoverArea(NSPoint(x: 0, y: 0)) == false,
                       "无图标无面板时处处不保持")

            var hoverIntent = PanelHoverIntent()
            let hoverToken1 = hoverIntent.begin(.show)
            try expect(hoverIntent.consume(hoverToken1), "首次触发应生效")
            try expect(!hoverIntent.consume(hoverToken1), "同 token 二次触发须被丢弃")
            let hoverToken2 = hoverIntent.begin(.hide)
            hoverIntent.cancel()
            try expect(!hoverIntent.consume(hoverToken2), "取消后的触发须被丢弃")
            let hoverToken3 = hoverIntent.begin(.show)
            _ = hoverIntent.begin(.hide)
            try expect(!hoverIntent.consume(hoverToken3), "被新转换顶替的旧 token 须失效")

            try expect(panelHoverClickOutcome(isShown: false, presentedByHover: false) == .present, "未打开点击=打开")
            try expect(panelHoverClickOutcome(isShown: true, presentedByHover: false) == .close, "普通常开点击=关闭")
            try expect(panelHoverClickOutcome(isShown: true, presentedByHover: true) == .pin, "hover 打开首次点击=固定常开")

            // 连接设置 / 解锁凭据交互反馈后的面板重展/常开判定矩阵：
            // - preview 下绝不弹真实 popover；
            // - 同步模态返回（.modalReturn）：关闭态一律重展，hover 态转 pin，常开态不变；
            // - 异步网络回调（.asyncCallback）：面板已关且用户已切走（appIsActive == false）不抢焦点打断，
            //   应用活跃时重展，面板已开且 hover 态转 pin。
            try expect(panelFeedbackPresentationAction(isPreview: true, isShown: false, presentedByHover: false, trigger: .modalReturn, appIsActive: true) == .none, "preview 关闭态不重展")
            try expect(panelFeedbackPresentationAction(isPreview: true, isShown: true, presentedByHover: true, trigger: .asyncCallback, appIsActive: true) == .none, "preview hover 态不动")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: false, presentedByHover: false, trigger: .modalReturn, appIsActive: false) == .reopen, "模态弹窗返回后关闭态必须重展")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: false, presentedByHover: true, trigger: .modalReturn, appIsActive: true) == .reopen, "关闭态无论旧标记如何都重展")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: false, presentedByHover: false, trigger: .asyncCallback, appIsActive: false) == .none, "异步回调时用户已切走不得弹窗打断")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: false, presentedByHover: false, trigger: .asyncCallback, appIsActive: true) == .reopen, "异步回调时应用仍活跃且面板关闭应重展")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: true, presentedByHover: true, trigger: .asyncCallback, appIsActive: false) == .pin, "hover 态展示异步反馈须转常开防收起")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: true, presentedByHover: true, trigger: .modalReturn, appIsActive: true) == .pin, "hover 态展示同步反馈须转常开防收起")
            try expect(panelFeedbackPresentationAction(isPreview: false, isShown: true, presentedByHover: false, trigger: .asyncCallback, appIsActive: true) == .none, "已常开面板保持现状")
            // 同步断言 PanelHoverController 状态机（直接观察 pendingTransitionForTesting，杜绝异步假阳性）
            do {
                var feedbackShown = false
                var feedbackByHover = false
                let feedbackHover = PanelHoverController(iconView: nil)
                feedbackHover.isPanelShown = { feedbackShown }
                feedbackHover.presentedByHover = { feedbackByHover }
                feedbackHover.setEnabled(true)
                feedbackShown = true; feedbackByHover = true
                feedbackHover.panelExited()
                try expect(feedbackHover.pendingTransitionForTesting == .hide, "hover 态离开面板必须排起延迟收起")
                feedbackByHover = false
                feedbackHover.cancelPending()
                try expect(feedbackHover.pendingTransitionForTesting == nil, "反馈转常开并取消后待执行收起必须清空")
                feedbackHover.iconExited()
                feedbackHover.panelExited()
                try expect(feedbackHover.pendingTransitionForTesting == nil, "常开态离开图标或面板不得再次排起收起")
            }

            let hoverSuite = "GLMHoverTest.\(UUID().uuidString)"
            let hoverDefaults = UserDefaults(suiteName: hoverSuite)!
            defer { hoverDefaults.removePersistentDomain(forName: hoverSuite) }
            try expect(GLMPanelHoverPreference.load(from: hoverDefaults), "悬停偏好缺省必须为开")
            hoverDefaults.set(false, forKey: GLMPanelHoverPreference.defaultsKey)
            try expect(!GLMPanelHoverPreference.load(from: hoverDefaults), "悬停偏好写入后须如实读取")

            // 标准主菜单：确保 .accessory 应用注册 Edit 快捷键且不注册 ⌘Q（避免绕过 GLMPanelRootView）
            let mainMenu = AppDelegate.makeMainMenu()
            try expect(mainMenu.items.count == 2, "mainMenu 应包含 App 占位与 Edit 两个顶层项")
            guard let editSubmenu = mainMenu.items[1].submenu else {
                try expect(false, "mainMenu 缺少 Edit 子菜单")
                return 1
            }
            let expectedEditItems: [(Selector, String, NSEvent.ModifierFlags)] = [
                (Selector(("undo:")), "z", .command),
                (Selector(("redo:")), "z", [.command, .shift]),
                (#selector(NSText.cut(_:)), "x", .command),
                (#selector(NSText.copy(_:)), "c", .command),
                (#selector(NSText.paste(_:)), "v", .command),
                (#selector(NSText.selectAll(_:)), "a", .command),
            ]
            for (action, key, mask) in expectedEditItems {
                let matched = editSubmenu.items.first { $0.action == action }
                try expect(matched?.keyEquivalent == key && matched?.keyEquivalentModifierMask == mask,
                           "mainMenu Edit 项缺失或快捷键不符：\(action)")
            }
            let allMenuItems = mainMenu.items.flatMap { [$0] + ($0.submenu?.items ?? []) }
            try expect(!allMenuItems.contains { $0.keyEquivalent.lowercased() == "q" },
                       "mainMenu 不得注册 ⌘Q，保留 GLMPanelRootView 面板内精确退出逻辑")

            print("GlmUsage --self-test: PASS (strict quota/remote parsing, Start Plan SQLite/window/model/daily merge, partial windows, independent freshness, card expiry/retention, refresh gate/schedule, serialized callback merge, menubar alignment, update check release version compare/assets, daily timeline/frame/comparison fixtures, reset-card idempotency outcome/persistence, cycle credit budget parse/weights/dynamic walk, panel card layout normalization/migration, panel snapshot equality/quantization/structural classification, status writer atomic/dedup/heartbeat/coalesce, local stats single-connection batch equivalence, launch agent toggle decision matrix/helper script/receipt, panel hover geometry/intent/click-outcome/preference, edit main menu shortcuts)")
            return 0
        } catch {
            fputs("GlmUsage --self-test: FAIL: \(error)\n", stderr)
            return 1
        }
    }
}

if CommandLine.arguments.contains("--self-test") {
    exit(GLMOfflineRegression.run())
}

if CommandLine.arguments.contains("--peak-test") {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH:mm"
    f.timeZone = Peak.tz
    let peakLine = "🔥 高峰期 · 积分全价（18:00 后恢复 5 折）"
    func offPeak(_ next: String) -> String { "⚡ 非高峰 · 积分 5 折（下个高峰 \(next)）" }
    let cases: [(String, String?, String)] = [
        ("2026-09-24 15:00", "🔥", peakLine),
        ("2026-10-08 09:00", nil, offPeak("今天 14:00")),
        ("2026-10-08 14:00", "🔥", peakLine),
        ("2026-10-08 17:59", "🔥", peakLine),
        ("2026-10-08 18:00", nil, offPeak("明天 14:00")),
        ("2026-10-08 15:00", "🔥", peakLine),
        ("2026-10-08 21:00", nil, offPeak("明天 14:00")),
        ("2026-10-09 01:00", nil, offPeak("今天 14:00")),
    ]
    var failures = 0
    for (c, emoji, line) in cases {
        guard let d = f.date(from: c) else {
            fputs("FAIL \(c): invalid fixture\n", stderr)
            failures += 1
            continue
        }
        let r = Peak.evaluate(at: d)
        if r.emoji == emoji && r.line == line {
            print("PASS \(c)")
        } else {
            fputs("FAIL \(c)\n  expected: \(emoji ?? "-") | \(line)\n  actual:   \(r.emoji ?? "-") | \(r.line)\n", stderr)
            failures += 1
        }
    }
    print("GlmUsage --peak-test: \(cases.count - failures)/\(cases.count) passed")
    exit(failures == 0 ? 0 : 1)
}

// 离线菜单栏图标预览：按生产画法渲染一张带 🔥 badge + 今日柱（矮绿柱露出完整预设虚线轮廓）
// 的 PNG（不启动 GUI、不读凭据），供 badge/今日柱几何调整时放大对比。用法：--preview-menubar <path>
if let i = CommandLine.arguments.firstIndex(of: "--preview-menubar"), CommandLine.arguments.count > i + 1 {
    let line1 = StackImage.Line(badge: "🔥", label: "5H", value: "88%", remaining: 0.88)
    let line2 = StackImage.Line(badge: "", label: "7D", value: "45%", remaining: 0.45)
    let img = StackImage.make(line1: line1, line2: line2, todayBar: StackImage.TodayBar(ratio: 0.35))
    if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        let path = CommandLine.arguments[i + 1]
        try? png.write(to: URL(fileURLWithPath: path))
        print("GlmUsage --preview-menubar: \(img.size) -> \(path)")
    } else {
        fputs("GlmUsage --preview-menubar: render failed\n", stderr)
        exit(1)
    }
    exit(0)
}


if CommandLine.arguments.contains("--once") {
    onceMode()
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)   // 不显示 Dock 图标
let delegate = AppDelegate()
app.delegate = delegate
app.run()
