import Foundation
import Security

// 仅允许固定操作。套接字对端不能指定任意钥匙串、服务名、账号或文件路径。
enum GLMKeychainAction: Int32 {
    case readPlan = 1, unlockPlan = 2, savePlan = 3, deletePlan = 4, readZCode = 5, unlockZCode = 6

    var interactive: Bool {
        switch self {
        case .readPlan, .readZCode: return false
        case .unlockPlan, .unlockZCode, .savePlan, .deletePlan: return true
        }
    }
}

struct GLMKeychainReply {
    let status: OSStatus
    var data: Data?
    static let unavailable = GLMKeychainReply(status: errSecNotAvailable)
    static let invalid = GLMKeychainReply(status: errSecParam)
    static let guardFailed = GLMKeychainReply(status: Int32.min)
}

#if GLM_KEYCHAIN_XPC
@objc(GLMKeychainRPC)
protocol GLMKeychainRPC {
    func hello(_ reply: @escaping (Int32, Int32) -> Void)
    func perform(_ operation: Int32, payload: Data?, reply: @escaping (Int32, Data?) -> Void)
}

enum GLMKeychainPeer {
    static let protocolVersion: Int32 = 1
    #if GLM_KEYCHAIN_LAB
    static let host = "com.local.glm-usage.auth-lab"
    #else
    static let host = "com.local.glm-usage"
    #endif
    static let service = host + ".keychain"

    // 叶证书指纹由构建脚本写入双方已签名的 Info.plist。缺失或格式不符一律拒绝。
    static func requirement(for peer: String, signer: String?) -> String? {
        guard peer == host || peer == service, let signer, signer.utf8.count == 40,
              signer.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        let value = "identifier \"\(peer)\" and certificate leaf = H\"\(signer)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(value as CFString, [], &requirement) == errSecSuccess else { return nil }
        return value
    }

    static func bind(_ connection: NSXPCConnection, to peer: String) -> Bool {
        let signer = Bundle.main.object(forInfoDictionaryKey: "GLMKeychainSigner") as? String
        guard let requirement = requirement(for: peer, signer: signer) else { return false }
        connection.setCodeSigningRequirement(requirement)
        return true
    }
}
#endif
