import Foundation
import CryptoKit

/// session 仅在进程内比较，跨进程使用随机盐，不能写日志或文件。
enum GLMResetIdentity {
    private static let sessionSalt = UUID().uuidString
    static let volatileOwner = "volatile:" + UUID().uuidString
    private static let lock = NSLock()
    private static var volatileSessions: [String: String] = [:]

    private static func digest(_ parts: [String]) -> String {
        var bytes = Data()
        for part in parts {
            let data = Data(part.utf8)
            var length = UInt64(data.count).bigEndian
            withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
            bytes.append(data)
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    static func session(jwt: String, maas: String) -> String {
        digest(["glm-reset-session-v1", sessionSalt, jwt, maas])
    }
    /// 已验证的同源账号标识单向散列；直接和关联账号保持不同域。
    static func accountOwner(kind: String, id: String) -> String {
        "account:" + digest(["glm-reset-account-v1", kind, id])
    }
    static func directOwner(token: String?, userInfoJSON: String?, maas: String) -> String? {
        guard !maas.isEmpty, token?.trimmingCharacters(in: .whitespacesAndNewlines) == maas,
              let json = userInfoJSON,
              let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let raw = obj["id"] as? String else { return nil }
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        return accountOwner(kind: "direct", id: id)
    }
    static func linkedOwner(token: String, customerId: String?, maas: String) -> String? {
        guard !maas.isEmpty, token == maas, let raw = customerId else { return nil }
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        return accountOwner(kind: "linked", id: id)
    }
    static func rememberVolatile(key: String, session: String) {
        lock.lock(); defer { lock.unlock() }
        volatileSessions[key] = session
    }
    static func matchesVolatile(key: String, session: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return volatileSessions[key] == session
    }
    static func forgetVolatile(key: String) {
        lock.lock(); defer { lock.unlock() }
        volatileSessions.removeValue(forKey: key)
    }
}
