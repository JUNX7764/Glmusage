import Foundation
import CryptoKit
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

// Only this app's dedicated item is accessed; background reads must never prompt.
enum GLMPlanKeychain {
    static let service = "com.local.glm-usage.coding-plan"
    static let account = "api-key"
    typealias ReadResult = GLMKeychainReadResult
    static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
    static func read(interactive: Bool = false) -> ReadResult {
        var q = query()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        GLMKeychainLock.applyQueryInteraction(&q, interactive: interactive)
        return GLMKeychainLock.withUserInteractionAllowed(interactive: interactive) {
            var result: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &result)
            return ReadResult.from(status: status, result: result)
        } ?? .unavailable
    }
    // Called only after the user submits a verified key. Existing items are updated in place;
    // an access denial never deletes the old item.
    static func save(_ key: String) -> Bool {
        GLMKeychainLock.withUserInteractionAllowed(interactive: true) {
            let q = query()
            let data = Data(key.utf8)
            let status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecSuccess { return true }
            guard status == errSecItemNotFound else { return false }
            var item = q
            item[kSecValueData as String] = data
            return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        } ?? false
    }

    // 仅「断开连接」入口调用：用户显式放弃已保存的连接，回退凭据库自动读取。
    static func delete() -> Bool {
        GLMKeychainLock.withUserInteractionAllowed(interactive: true) {
            let status = SecItemDelete(query() as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        } ?? false
    }
}

// ZCode 新版凭据（enc:v2:os:）的加密密钥托管在 login keychain。授权一次后进程可静默
// 读取；读取结果仅进程内缓存，绝不落盘。后台路径一律 non-interactive（与 GLMPlanKeychain
// 同一红线：background reads must never prompt），交互式读取只在用户显式解锁时发生。
enum ZCodeSystemKey {
    static let service = "ZCode Credential Encryption"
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
    static func valueData(interactive: Bool) -> Data? {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: accountHex(forPath: CredStore.credPath),
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        GLMKeychainLock.applyQueryInteraction(&q, interactive: interactive)
        return GLMKeychainLock.withUserInteractionAllowed(interactive: interactive) {
            var result: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
                  let raw = result as? Data,
                  let text = String(data: raw, encoding: .utf8), !text.isEmpty else { return nil }
            return CredStore.base64urlDecode(text)
        } ?? nil
    }

    /// 后台读取：优先进程内缓存，miss 时 non-interactive 查询（成功才缓存；失败不缓存，
    /// 下一轮刷新会重试，用户授权后自动恢复）。
    static func shared() -> Data? {
        lock.lock(); let hit = cached; lock.unlock()
        if let hit { return hit }
        guard let fresh = valueData(interactive: false) else { return nil }
        cache(fresh)
        return fresh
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
    static func forgetSavedKey(delete: () -> Bool = GLMPlanKeychain.delete) -> Bool {
        guard delete() else { return false }
        savedKeyLock.lock()
        _savedKey = .missing
        savedKeyLock.unlock()
        return true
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
    static var hasEnvironmentKey: Bool {
        ProcessInfo.processInfo.environment[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    static var isSavedKeyActive: Bool {
        if hasEnvironmentKey { return false }
        if case .key = readSavedKey() { return true }
        return false
    }
    // 条目存在但当前二进制不在 ACL（更新后签名指纹变化）→ 交互式解锁可恢复
    static var savedKeyNeedsUnlock: Bool {
        if case .unavailable = readSavedKey() { return true }
        return false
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

    static func credentialRecord() -> [String: String]? {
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
        if hasEnvironmentKey { return nil }
        guard let obj = credentialRecord(), preferredApiKey(record: obj) == nil else { return nil }
        return zcodeAccountEmail(record: obj)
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
