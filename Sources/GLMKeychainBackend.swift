import Foundation
import CryptoKit
import Security

#if !GLM_KEYCHAIN_XPC || GLM_KEYCHAIN_SERVICE
/// 签名构建只把这份实现编入内置服务。无证书的本地构建在应用内直接调用。
enum GLMKeychainBackend {
    private static func query(plan: Bool) -> [String: Any]? {
        #if GLM_KEYCHAIN_LAB
        guard let path = Bundle.main.object(forInfoDictionaryKey: "GLMKeychainLabPath") as? String,
              let keychain = GLMKeychainLab.open(path) else { return nil }
        let service = plan ? "com.local.glm-usage.auth-lab.plan" : "com.local.glm-usage.auth-lab.zcode"
        let account = plan ? "api-key" : "fixture-zcode"
        #else
        let service = plan ? "com.local.glm-usage.coding-plan" : "ZCode Credential Encryption"
        let path = NSHomeDirectory() + "/.zcode/v2/credentials.json"
        let account = plan ? "api-key" : SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        #endif
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account
        ]
        #if GLM_KEYCHAIN_LAB
        q[kSecMatchSearchList as String] = [keychain]
        #endif
        return q
    }

    static func run(_ action: GLMKeychainAction, payload: Data?) -> GLMKeychainReply {
        guard action == .savePlan ? (payload != nil && payload?.isEmpty == false) : payload == nil else { return .invalid }
        return GLMKeychainLock.withUserInteractionAllowed(interactive: action.interactive) {
            guard var q = query(plan: action != .readZCode && action != .unlockZCode) else { return .unavailable }
            switch action {
            case .readPlan, .unlockPlan, .readZCode, .unlockZCode:
                q[kSecReturnData as String] = true
                q[kSecMatchLimit as String] = kSecMatchLimitOne
                GLMKeychainLock.applyQueryInteraction(&q, interactive: action.interactive)
                var result: CFTypeRef?
                let status = SecItemCopyMatching(q as CFDictionary, &result)
                return GLMKeychainReply(status: status, data: status == errSecSuccess ? result as? Data : nil)
            case .savePlan:
                guard let payload, String(data: payload, encoding: .utf8) != nil else { return .invalid }
                let update = SecItemUpdate(q as CFDictionary, [kSecValueData as String: payload] as CFDictionary)
                guard update == errSecItemNotFound else { return GLMKeychainReply(status: update) }
                #if GLM_KEYCHAIN_LAB
                guard let scoped = q.removeValue(forKey: kSecMatchSearchList as String) as? [SecKeychain],
                      let keychain = scoped.first else { return .unavailable }
                q[kSecUseKeychain as String] = keychain
                #endif
                q[kSecValueData as String] = payload
                return GLMKeychainReply(status: SecItemAdd(q as CFDictionary, nil))
            case .deletePlan:
                return GLMKeychainReply(status: SecItemDelete(q as CFDictionary))
            }
        } ?? .guardFailed
    }
}
#endif
