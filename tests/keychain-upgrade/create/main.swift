import Foundation
import Security
import LocalAuthentication

/// 只比较默认串与搜索列表的引用，不读取其中的条目、不修改偏好。
private struct Preferences {
    let primary: SecKeychain
    let search: CFArray

    init?() {
        var keychain: SecKeychain?
        var list: CFArray?
        guard SecKeychainCopyDefault(&keychain) == errSecSuccess, let keychain,
              SecKeychainCopySearchList(&list) == errSecSuccess, let list else { return nil }
        primary = keychain
        search = list
    }

    func unchanged() -> Bool {
        guard let after = Preferences() else { return false }
        return CFEqual(primary, after.primary) && CFEqual(search, after.search)
    }
}

private func create(_ path: String, seed: Bool) -> Bool {
    guard GLMKeychainLab.validLocation(path, creating: true), let before = Preferences() else { return false }
    var ref: SecKeychain?
    let password = GLMKeychainLab.password
    let result = password.withCString {
        SecKeychainCreate(path, UInt32(password.utf8.count), $0, false, nil, &ref)
    }
    guard before.unchanged(), result == errSecSuccess, let keychain = ref,
          GLMKeychainLab.matches(keychain, path) else { return false }
    if seed {
        let context = LAContext()
        context.interactionNotAllowed = true
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseKeychain as String: keychain,
            kSecUseAuthenticationContext as String: context,
            kSecAttrService as String: "com.local.glm-usage.auth-lab.plan",
            kSecAttrAccount as String: "api-key",
            kSecValueData as String: Data("fixture-from-old-build".utf8)
        ]
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { return false }
    }
    return before.unchanged()
}

private func run(_ args: [String]) -> Bool {
    guard args.count == 2 || (args.count == 3 && args[2] == "--seed") else { return false }
    var allowed = DarwinBoolean(false)
    guard SecKeychainGetUserInteractionAllowed(&allowed) == errSecSuccess,
          SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { return false }
    let success = create(args[1], seed: args.count == 3)
    return SecKeychainSetUserInteractionAllowed(allowed.boolValue) == errSecSuccess && success
}

guard run(CommandLine.arguments) else {
    fputs("GLM lab setup failed. Check private directory, fresh path and keychain isolation.\n", stderr)
    exit(1)
}
print("GLM lab keychain created. Default and search list unchanged.")
