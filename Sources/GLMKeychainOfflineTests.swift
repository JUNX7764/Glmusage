import Foundation
import Security
import LocalAuthentication

// Exercises query construction and the legacy gate using in-memory fakes only.
enum GLMKeychainOfflineTests {
    static func failures() -> [String] {
        var failures: [String] = []
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            if !condition() { failures.append(message) }
        }

        var background: [String: Any] = [:]
        GLMKeychainLock.applyQueryInteraction(&background, interactive: false)
        check((background[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed == true,
              "background query must carry a non-interactive LAContext")
        var foreground: [String: Any] = [:]
        GLMKeychainLock.applyQueryInteraction(&foreground, interactive: true)
        check(foreground[kSecUseAuthenticationContext as String] == nil,
              "interactive query must not be forced non-interactive")

        if case .missing = GLMKeychainReadResult.from(status: errSecItemNotFound, result: nil) {} else {
            failures.append("only item-not-found must map to missing")
        }
        for status in [errSecInteractionNotAllowed, errSecAuthFailed, errSecParam, errSecSuccess] {
            if case .unavailable = GLMKeychainReadResult.from(status: status, result: nil) {} else {
                failures.append("access failure or missing data must not trigger fallback")
            }
        }
        let fakeData = Data("fake-key".utf8) as CFData
        if case .key(let key) = GLMKeychainReadResult.from(status: errSecSuccess, result: fakeData), key == "fake-key" {} else {
            failures.append("valid keychain data must be returned")
        }
        if case .unavailable = GLMKeychainReadResult.from(status: errSecSuccess, result: Data() as CFData) {} else {
            failures.append("empty keychain data must be unavailable")
        }

        var allowed = true
        var bodyRuns = 0
        var calls: [Bool] = []
        let normal = GLMLegacyKeychainInteractionGate(get: { (errSecSuccess, allowed) }, set: {
            calls.append($0); allowed = $0; return errSecSuccess
        })
        let value = normal.perform(interactive: false) { () -> Int in
            bodyRuns += 1
            check(!allowed, "background body must run while interaction is disabled")
            return 42
        }
        check(value == 42 && allowed && calls == [false, true] && bodyRuns == 1,
              "background gate must restore prior state")
        calls.removeAll()
        allowed = false
        _ = normal.perform(interactive: false) { bodyRuns += 1 }
        check(!allowed && calls.isEmpty, "already disabled state must remain unchanged")
        _ = normal.perform(interactive: true) { bodyRuns += 1 }
        check(!allowed && calls.isEmpty, "interactive operation must preserve existing state")

        let getFailure = GLMLegacyKeychainInteractionGate(get: { (errSecParam, true) }, set: { _ in errSecSuccess })
        var blockedRuns = 0
        let getResult: Void? = getFailure.perform(interactive: false) { blockedRuns += 1 }
        check(getResult == nil && blockedRuns == 0, "failed state read must block background operation")
        let getInteractiveResult: Void? = getFailure.perform(interactive: true) { blockedRuns += 1 }
        check(getInteractiveResult == nil && blockedRuns == 0, "failed state read must block interactive operation")

        var disableState = true
        var disableCalls: [Bool] = []
        let disableFailure = GLMLegacyKeychainInteractionGate(get: { (errSecSuccess, disableState) }, set: {
            disableCalls.append($0)
            disableState = $0 // Model a setter that changes state even when reporting failure.
            return $0 ? errSecSuccess : errSecParam
        })
        let disableResult: Void? = disableFailure.perform(interactive: false) { blockedRuns += 1 }
        check(disableResult == nil && blockedRuns == 0 && disableState && disableCalls == [false, true],
              "failed disable must block operation and attempt restoration")

        var restoreState = true
        var restoreFailures = 2
        let restoreGate = GLMLegacyKeychainInteractionGate(get: { (errSecSuccess, restoreState) }, set: {
            if $0 && restoreFailures > 0 { restoreFailures -= 1; return errSecParam }
            restoreState = $0; return errSecSuccess
        })
        let restoreResult = restoreGate.perform(interactive: false) { () -> Int in 7 }
        check(restoreResult == nil && !restoreState, "failed restoration must discard result")
        let blockedResult: Void? = restoreGate.perform(interactive: true) { blockedRuns += 1 }
        check(blockedResult == nil && blockedRuns == 0, "pending failed restoration must block other operations")
        let recovered = restoreGate.perform(interactive: true) { () -> Int in 9 }
        check(recovered == 9 && restoreState, "gate must restore state before resuming")

        var concurrentState = true
        var active = 0
        var overlap = false
        var completed = 0
        let concurrentGate = GLMLegacyKeychainInteractionGate(get: { (errSecSuccess, concurrentState) }, set: {
            concurrentState = $0; return errSecSuccess
        })
        DispatchQueue.concurrentPerform(iterations: 256) { index in
            _ = concurrentGate.perform(interactive: index.isMultiple(of: 2)) {
                active += 1
                if active != 1 { overlap = true }
                if !index.isMultiple(of: 2) && concurrentState { overlap = true }
                completed += 1
                active -= 1
            }
        }
        check(!overlap && completed == 256 && active == 0 && concurrentState,
              "interactive and background operations must serialize and restore state")
        return failures
    }
}
