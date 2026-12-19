import Foundation
import Security
import LocalAuthentication

// File-based macOS keychains can ignore per-query authentication UI controls. Keep
// the legacy process-wide guard here until background legacy reads are redesigned.
// The gate serializes every app-owned keychain operation, including interactive ones.
final class GLMLegacyKeychainInteractionGate {
    typealias Get = () -> (OSStatus, Bool)
    typealias Set = (Bool) -> OSStatus
    private let lock = NSLock()
    private let get: Get
    private let set: Set
    // A failed restoration blocks all further operations until restoration succeeds.
    private var pendingRestore: Bool?

    init(get: @escaping Get, set: @escaping Set) {
        self.get = get
        self.set = set
    }

    func perform<T>(interactive: Bool, _ body: () -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        if let pending = pendingRestore {
            guard set(pending) == errSecSuccess else { return nil }
            pendingRestore = nil
        }
        let (status, wasAllowed) = get()
        guard status == errSecSuccess else { return nil }
        if interactive || !wasAllowed { return body() }

        // Even a failed setter may have changed the process state; attempt restore.
        guard set(false) == errSecSuccess else {
            if set(wasAllowed) != errSecSuccess { pendingRestore = wasAllowed }
            return nil
        }
        let result = body()
        guard set(wasAllowed) == errSecSuccess else {
            pendingRestore = wasAllowed
            return nil
        }
        return result
    }
}

enum GLMKeychainReadResult {
    case key(String), missing, unavailable(OSStatus?)

    // Only a definite item-not-found permits falling back to another credential.
    static func from(status: OSStatus, result: CFTypeRef?) -> Self {
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess else { return .unavailable(status) }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return .unavailable(errSecDecode) }
        return .key(value)
    }
}

enum GLMKeychainLock {
    private static let gate = GLMLegacyKeychainInteractionGate(get: {
        var allowed: DarwinBoolean = false
        let status = SecKeychainGetUserInteractionAllowed(&allowed)
        return (status, allowed.boolValue)
    }, set: { allowed in
        SecKeychainSetUserInteractionAllowed(allowed)
    })

    static func withUserInteractionAllowed<T>(interactive: Bool, _ body: () -> T) -> T? {
        gate.perform(interactive: interactive, body)
    }

    // This additional query-level control protects Data Protection items too.
    static func applyQueryInteraction(_ query: inout [String: Any], interactive: Bool) {
        if !interactive {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
    }
}
