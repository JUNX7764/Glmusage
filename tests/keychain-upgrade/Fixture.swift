import Foundation
import Security

/// 只编入升级演练程序。公开测试口令仅能用于一次性私有测试串。
enum GLMKeychainLab {
    static let password = "GLM-Lab-Only-47"

    static func validLocation(_ path: String, creating: Bool) -> Bool {
        guard path.hasPrefix("/"), path.hasSuffix("/GlmUsageLab.keychain"),
              !path.contains("/login.keychain"), !path.utf8.contains(0) else { return false }
        let directory = (path as NSString).deletingLastPathComponent
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else { return false }
        // Security.framework 在部分系统使用带 -db 的物理文件，API 仍可能返回逻辑路径。
        var found = false
        for file in [path, path + "-db"] {
            if lstat(file, &info) == 0 {
                guard !creating, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                      info.st_nlink == 1 else { return false }
                found = true
            } else if errno != ENOENT { return false }
        }
        return creating || found
    }

    static func matches(_ keychain: SecKeychain, _ path: String) -> Bool {
        guard validLocation(path, creating: false) else { return false }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        var count = UInt32(buffer.count)
        guard SecKeychainGetPath(keychain, &count, &buffer) == errSecSuccess,
              count > 0, count < buffer.count else { return false }
        let actual = URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path
        let expected = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return actual == expected || actual == expected + "-db"
    }

    static func open(_ path: String) -> SecKeychain? {
        guard validLocation(path, creating: false) else { return nil }
        var ref: SecKeychain?
        var state: SecKeychainStatus = 0
        guard SecKeychainOpen(path, &ref) == errSecSuccess, let keychain = ref,
              matches(keychain, path), SecKeychainGetStatus(keychain, &state) == errSecSuccess
        else { return nil }
        let result = password.withCString {
            SecKeychainUnlock(keychain, UInt32(password.utf8.count), $0, true)
        }
        guard result == errSecSuccess, SecKeychainGetStatus(keychain, &state) == errSecSuccess,
              state & UInt32(kSecUnlockStateStatus) != 0 else { return nil }
        return keychain
    }
}
