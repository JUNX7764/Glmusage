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

        func cacheChecks() {
            let cache = GLMSavedPlanCache()
            let denied: GLMKeychainReadResult = .unavailable(errSecInteractionNotAllowed)
            func unexpected() -> GLMKeychainReadResult {
                failures.append("unexpected keychain lookup")
                return denied
            }
            check(!cache.retryIfDue(manual: true, now: 0, lookup: unexpected), "initial refresh must not double-read")
            _ = cache.read(now: 0) { denied }
            check(cache.readIssue == "OSStatus \(errSecInteractionNotAllowed)", "diagnostics must report only the code")
            for (start, deadline) in [(0, 10), (10, 40), (40, 100), (100, 400), (400, 700)] {
                _ = cache.read(now: Double(deadline), lookup: unexpected)
                check(!cache.retryIfDue(manual: false, now: Double(deadline - 1), lookup: unexpected), "early retry")
                var calls = 0
                let recovered = cache.retryIfDue(manual: false, now: Double(deadline)) {
                    calls += 1
                    check(!cache.retryIfDue(manual: true, now: Double(deadline), lookup: unexpected), "duplicate in-flight retry")
                    return denied
                }
                check(!recovered && calls == 1, "backoff or denial at \(start)")
            }
            check(cache.retryIfDue(manual: true, now: 701) { .key("fixture-manual") }, "manual retry must run immediately")
            check(cache.readIssue == nil && !cache.retryIfDue(manual: true, now: 702, lookup: unexpected), "retry after recovery")
            if case .key("fixture-manual") = cache.read(lookup: unexpected) {} else { failures.append("manual key lost") }

            let auto = GLMSavedPlanCache()
            _ = auto.read(now: 0) { .unavailable(nil) }
            check(auto.readIssue == "interactionGuardFailed", "non-interactive guard issue missing")
            check(auto.retryIfDue(manual: false, now: 10) { .key("fixture-restored") }, "silent recovery")
            check(auto.readIssue == nil, "stale keychain failure after recovery")
            auto.replace(with: .missing)
            check(!auto.retryIfDue(manual: true, lookup: unexpected), "disconnected key re-read")

            for replacement in [GLMKeychainReadResult.missing, .key("fixture-replaced")] {
                let changing = GLMSavedPlanCache()
                _ = changing.read(now: 0) { denied }
                let applied = changing.retryIfDue(manual: false, now: 10) {
                    changing.replace(with: replacement)
                    return .key("fixture-stale")
                }
                check(!applied, "stale response applied to a new connection")
                switch (replacement, changing.read(lookup: unexpected)) {
                case (.missing, .missing), (.key("fixture-replaced"), .key("fixture-replaced")): break
                default: failures.append("stale retry replaced a more recent user action")
                }
            }
            let absent = GLMSavedPlanCache()
            _ = absent.read(now: 0) { denied }
            check(absent.retryIfDue(manual: false, now: 10) { .missing }, "confirmed missing did not restore normal resolution")
            if case .missing = absent.read(lookup: unexpected) {} else { failures.append("missing state was not retained") }
        }
        cacheChecks()

        let zcode = GLMZCodeKeyCache()
        var reads = 0
        func unavailable() -> Data? { reads += 1; return nil }
        for _ in 0..<6 { _ = zcode.read(clock: { 10 }, lookup: unavailable) }
        _ = zcode.read(clock: { 14.9 }, lookup: unavailable)
        check(reads == 1 && !zcode.isUnlocked, "repeated ZCode fields must share one failed read")
        _ = zcode.read(clock: { 15 }, lookup: unavailable)
        check(reads == 2, "silent retry did not recover after the cooldown")
        zcode.allowRetry()
        let recoveredKey = zcode.read(clock: { 16 }) {
            reads += 1
            check(zcode.read(clock: { 16 }, lookup: unavailable) == nil, "concurrent read must not block")
            zcode.unlock(Data([1]))
            return Data([2])
        }
        check(recoveredKey == Data([1]) && zcode.read(lookup: unavailable) == recoveredKey && reads == 3,
              "an explicit unlock must supersede an older background lookup")

        for operation in [GLMKeychainAction.savePlan, .deletePlan, .readPlan, .readZCode] {
            let reply = GLMKeychainClient.validatedReply(.unavailable, after: operation)
            let mutation = operation == .savePlan || operation == .deletePlan
            check((reply.status == GLMKeychainClient.unconfirmedWrite) == mutation, "lost write must be distinguished from a read failure")
        }
        #if GLM_KEYCHAIN_XPC
        let signer = String(repeating: "a", count: 40)
        check(GLMKeychainPeer.requirement(for: GLMKeychainPeer.host, signer: signer) != nil,
              "host signing requirement did not compile")
        check(GLMKeychainPeer.requirement(for: GLMKeychainPeer.service, signer: nil) == nil &&
              GLMKeychainPeer.requirement(for: GLMKeychainPeer.service, signer: String(repeating: "x", count: 40)) == nil &&
              GLMKeychainPeer.requirement(for: "other", signer: signer) == nil, "invalid peer identity accepted")
        #endif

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
