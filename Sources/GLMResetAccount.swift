import Foundation

extension CredStore {
    /// 只使用与本次 maas 同源的服务器账号标识；无法证实时不猜测。
    static func resetAccountOwner(record: [String: String], maas: String,
                                  secret: String? = nil, systemKey: Data? = nil) -> String? {
        let direct = record["oauth:bigmodel:access_token"] ?? ""
        if !direct.isEmpty {
            let parts = decryptZCodeOAuthRecord(record, secret: secret, systemKey: systemKey)
            return GLMResetIdentity.directOwner(token: parts.token, userInfoJSON: parts.userInfoJSON, maas: maas)
        }
        guard let encrypted = record[GLMLinkedBigModel.credentialKey],
              let plain = decrypt(encrypted, secret: secret, systemKey: systemKey),
              let linked = GLMLinkedBigModel.parse(plain) else { return nil }
        return GLMResetIdentity.linkedOwner(token: linked.accessToken, customerId: linked.customerId, maas: maas)
    }
}
