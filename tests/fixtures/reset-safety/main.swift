import Foundation

func check(_ condition: @autoclosure () -> Bool, _ description: String) {
    guard condition() else { fatalError(description) }
}
func rejects(_ label: String, _ action: () throws -> Void) {
    do { try action(); fatalError("expected failure: \(label)") } catch {}
}

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let fm = FileManager.default
try fm.createDirectory(at: root, withIntermediateDirectories: true)
func directory(_ name: String) throws -> String {
    let path = root.appendingPathComponent(name, isDirectory: true).path
    try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
}
let now = Date(timeIntervalSince1970: 1_800_000_000)
let dir = try directory("roundtrip")
let missing = try GLMPendingResetStore.loadChecked(dir: dir)
check(missing.isEmpty, "missing file")
let ownerA = GLMResetIdentity.accountOwner(kind: "direct", id: "account-A")
let ownerB = GLMResetIdentity.accountOwner(kind: "direct", id: "account-B")
let sameInfo = #"{"id":" account-A ","rawProfile":{"email":"a@example.com"}}"#
check(GLMResetIdentity.directOwner(token: "direct-token", userInfoJSON: sameInfo, maas: "direct-token") == ownerA, "direct same source identity")
check(GLMResetIdentity.directOwner(token: "other-token", userInfoJSON: sameInfo, maas: "direct-token") == nil, "mismatched direct token")
check(GLMResetIdentity.directOwner(token: "direct-token", userInfoJSON: #"{"rawProfile":{"email":"a@example.com"}}"#, maas: "direct-token") == nil, "email cannot replace id")
check(GLMResetIdentity.linkedOwner(token: "linked-token", customerId: "account-A", maas: "linked-token") != ownerA, "linked and direct domains differ")
check(GLMResetIdentity.linkedOwner(token: "other-token", customerId: "account-A", maas: "linked-token") == nil, "mismatched linked token")
check(GLMResetIdentity.linkedOwner(token: "linked-token", customerId: nil, maas: "linked-token") == nil, "linked missing identity")
let original: [String: GLMPendingResetStore.Entry] = [
    "FIVE_HOUR": .init(key: "fixture-key", createdAt: now, owner: ownerA),
    "WEEK": .init(key: "expired-fixture", createdAt: now.addingTimeInterval(-8 * 86400), owner: ownerB)]
try GLMPendingResetStore.saveChecked(original, dir: dir)
let reloaded = try GLMPendingResetStore.loadChecked(dir: dir)
check(reloaded == original, "roundtrip must retain expired records")
let permissions = try fm.attributesOfItem(atPath: dir + "/pending-resets.json")[.posixPermissions] as? NSNumber
check(permissions?.intValue == 0o600, "only the owner should be able to read pending requests")
let future = GLMPendingResetStore.Entry(key: "future", createdAt: now.addingTimeInterval(1), owner: ownerA)
check(GLMPendingResetStore.decision(future, owner: ownerA, volatileSessionMatches: true, now: now) == .invalidRecord,
      "a clock reversal cannot extend the retry window")
let badKeys = try directory("bad-keys")
for key in ["", " ", " leading", "trailing ", "mid\nline", String(repeating: "x", count: 65)] {
    let invalid = GLMPendingResetStore.Entry(key: key, createdAt: now, owner: ownerA)
    check(GLMPendingResetStore.decision(invalid, owner: ownerA, volatileSessionMatches: true, now: now) == .invalidRecord,
          "invalid wire key was eligible for retry")
    let json: [String: Any] = ["WEEK": ["key": key, "at": now.timeIntervalSince1970, "owner": ownerA]]
    try JSONSerialization.data(withJSONObject: json).write(to: URL(fileURLWithPath: badKeys + "/pending-resets.json"))
    rejects("malformed pending key") { _ = try GLMPendingResetStore.loadChecked(dir: badKeys) }
    rejects("overwriting valid state with an invalid key") {
        try GLMPendingResetStore.saveChecked(["WEEK": invalid], dir: dir)
    }
}
rejects("same pending key in two different windows") {
    try GLMPendingResetStore.saveChecked(["WEEK": original["WEEK"]!, "FIVE_HOUR": original["WEEK"]!], dir: dir)
}
let afterInvalid = try GLMPendingResetStore.loadChecked(dir: dir)
check(afterInvalid == original, "a rejected save must leave the pending record intact")
check(GLMPendingResetStore.decision(reloaded["WEEK"], owner: ownerB, volatileSessionMatches: true, now: now) == .expired, "expired must block")
check(GLMPendingResetStore.decision(reloaded["FIVE_HOUR"], owner: ownerA, volatileSessionMatches: false, now: now) == .retry, "same verified account across sessions")
check(GLMPendingResetStore.decision(reloaded["FIVE_HOUR"], owner: ownerB, volatileSessionMatches: true, now: now) == .differentOwner, "other account cannot reuse or clear pending")
let legacy = GLMPendingResetStore.Entry(key: "legacy", createdAt: now)
check(GLMPendingResetStore.decision(legacy, owner: ownerA, volatileSessionMatches: true, now: now) == .unattributed, "legacy blocked")
let unknownEntry = GLMPendingResetStore.Entry(key: "volatile-key", createdAt: now, owner: GLMResetIdentity.volatileOwner)
let sessionA = GLMResetIdentity.session(jwt: "fixture-jwt-A", maas: "fixture-maas-A")
let sessionB = GLMResetIdentity.session(jwt: "fixture-jwt-B", maas: "fixture-maas-B")
check(sessionA != sessionB, "different credentials must yield distinct sessions")
check(GLMResetIdentity.session(jwt: "ab", maas: "c") != GLMResetIdentity.session(jwt: "a", maas: "bc"), "session input framing")
GLMResetIdentity.rememberVolatile(key: unknownEntry.key, session: sessionA)
check(GLMPendingResetStore.decision(unknownEntry, owner: GLMResetIdentity.volatileOwner,
    volatileSessionMatches: GLMResetIdentity.matchesVolatile(key: unknownEntry.key, session: sessionA), now: now) == .retry, "unknown same session retry")
check(GLMPendingResetStore.decision(unknownEntry, owner: GLMResetIdentity.volatileOwner,
    volatileSessionMatches: GLMResetIdentity.matchesVolatile(key: unknownEntry.key, session: sessionB), now: now) == .unattributed, "unknown changed session blocked")
check(GLMPendingResetStore.decision(unknownEntry, owner: "volatile:another-process", volatileSessionMatches: false, now: now) == .differentOwner, "unknown restart blocked")
let stored = try String(contentsOfFile: dir + "/pending-resets.json", encoding: .utf8)
check(!stored.contains("account-A") && !stored.contains("fixture-jwt") && !stored.contains("fixture-maas"), "raw identity or credential persisted")
try GLMPendingResetStore.saveChecked(reloaded, dir: dir)
let restarted = try GLMPendingResetStore.loadChecked(dir: dir)
check(restarted == reloaded, "restart preserves entries")
let fractional = GLMPendingResetStore.Entry(key: "fractional", createdAt: now.addingTimeInterval(0.1234), owner: ownerA)
let fractionalRoundtrip = GLMPendingResetStore.Entry(key: "fractional", createdAt: now.addingTimeInterval(0.1234001), owner: ownerA)
check(fractional.samePersistedRecord(as: fractionalRoundtrip), "minor floating point round trip")
let boundary = GLMPendingResetStore.Entry(key: "boundary", createdAt: now.addingTimeInterval(-GLMPendingResetStore.retention), owner: ownerA)
check(GLMPendingResetStore.decision(boundary, owner: ownerA, volatileSessionMatches: false, now: now) == .expired, "seven-day boundary")
var afterOtherAccountCleanup = restarted
afterOtherAccountCleanup.removeValue(forKey: "WEEK")
try GLMPendingResetStore.saveChecked(afterOtherAccountCleanup, dir: dir)
let afterCleanup = try GLMPendingResetStore.loadChecked(dir: dir)
check(afterCleanup["FIVE_HOUR"] == original["FIVE_HOUR"], "other account cleanup preserves first pending")
let oldDir = try directory("legacy")
try Data(#"{"WEEK":{"key":"old-fixture","at":1800000000}}"#.utf8)
    .write(to: URL(fileURLWithPath: oldDir + "/pending-resets.json"))
let oldLoaded = try GLMPendingResetStore.loadChecked(dir: oldDir)
check(GLMPendingResetStore.decision(oldLoaded["WEEK"], owner: ownerA, volatileSessionMatches: true, now: now) == .unattributed,
      "legacy on disk cannot migrate silently")
let malformed = try directory("malformed")
try Data(#"{"FIVE_HOUR":{"key":"fixture-key","at":1800000000},"WEEK":true}"#.utf8)
    .write(to: URL(fileURLWithPath: malformed + "/pending-resets.json"))
rejects("one invalid entry blocks all") { _ = try GLMPendingResetStore.loadChecked(dir: malformed) }
let wrongTime = try directory("wrong-time")
try Data(#"{"FIVE_HOUR":{"key":"fixture","at":true}}"#.utf8)
    .write(to: URL(fileURLWithPath: wrongTime + "/pending-resets.json"))
rejects("boolean timestamp") { _ = try GLMPendingResetStore.loadChecked(dir: wrongTime) }
let badPath = try directory("bad-path")
try fm.createDirectory(atPath: badPath + "/pending-resets.json", withIntermediateDirectories: true)
rejects("reading directory") { _ = try GLMPendingResetStore.loadChecked(dir: badPath) }
rejects("write failure") { try GLMPendingResetStore.saveChecked(reloaded, dir: badPath) }
let link = try directory("symlink")
try fm.createSymbolicLink(atPath: link + "/pending-resets.json", withDestinationPath: dir + "/pending-resets.json")
rejects("symlink") { _ = try GLMPendingResetStore.loadChecked(dir: link) }
let special = try directory("special")
check(mkfifo(special + "/pending-resets.json", 0o600) == 0, "create pending FIFO")
check(mkfifo(special + "/pending-resets.lock", 0o600) == 0, "create lock FIFO")
rejects("reading FIFO") { _ = try GLMPendingResetStore.loadChecked(dir: special) }
rejects("locking FIFO") { _ = try GLMPendingResetStore.Lock(dir: special) }
func testLock() throws {
    let first = try GLMPendingResetStore.Lock(dir: dir)
    rejects("concurrent lock") { _ = try GLMPendingResetStore.Lock(dir: dir) }
    withExtendedLifetime(first) {}
}
try testLock()
let again = try GLMPendingResetStore.Lock(dir: dir)
withExtendedLifetime(again) {}
print("reset safety fixture passed")
let known = GLMResetConfirmation(jwt: "fixture-jwt", maas: "fixture-maas", email: "user@example.com")
check(known.accountDescription.contains("user@example.com"), "verified email visible")
check(known.matches(jwt: "fixture-jwt", maas: "fixture-maas", email: "user@example.com"), "same account")
check(!known.matches(jwt: "changed", maas: "fixture-maas", email: "user@example.com"), "changed jwt")
check(!known.matches(jwt: "fixture-jwt", maas: "changed", email: "user@example.com"), "changed maas")
check(!known.matches(jwt: "fixture-jwt", maas: "fixture-maas", email: nil), "identity lost")
let unknown = GLMResetConfirmation(jwt: "fixture-jwt", maas: "fixture-maas", email: nil)
check(unknown.accountDescription.contains("身份未知"), "unknown identity explicit")
check(!unknown.accountDescription.contains("fixture"), "no token or id exposed")
print("reset confirmation fixture passed")
