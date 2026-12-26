import Foundation
import CoreFoundation
import Darwin

/// 重置卡未决请求跨重启保存。任何无法读取或解析的状态都必须阻止新请求。
enum GLMPendingResetStore {
    static let retention: TimeInterval = 7 * 24 * 3600

    struct Entry: Equatable {
        let key: String
        let createdAt: Date
        // nil 是旧版记录：无法证明归属，保留并阻止自动重试。
        var owner: String? = nil
        func samePersistedRecord(as other: Entry) -> Bool {
            key == other.key && owner == other.owner &&
                (createdAt.timeIntervalSince1970 * 1000).rounded() ==
                (other.createdAt.timeIntervalSince1970 * 1000).rounded()
        }
    }

    // 重试必须能原样发送。损坏的 key 不能被裁剪成另一个请求，也不能当作明确拒绝清理。
    static func isValidKey(_ key: String) -> Bool {
        (1...64).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    enum Decision: Equatable { case create, retry, expired, invalidRecord, unattributed, differentOwner }
    static func decision(_ entry: Entry?, owner: String, volatileSessionMatches: Bool,
                         now: Date = Date()) -> Decision {
        guard let entry else { return .create }
        let age = now.timeIntervalSince(entry.createdAt)
        guard isValidKey(entry.key), age.isFinite, age >= 0 else { return .invalidRecord }
        if age >= retention { return .expired }
        guard let existingOwner = entry.owner else { return .unattributed }
        guard existingOwner == owner else { return .differentOwner }
        if owner.hasPrefix("volatile:") && !volatileSessionMatches { return .unattributed }
        return .retry
    }

    enum StoreError: Error { case invalidData, busy, lockFailed }

    /// 将同一目录内的读取、写入和网络结果处理串行化；进程退出时系统自动释放。
    final class Lock {
        private let fd: Int32
        init(dir: String) throws {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let path = (dir as NSString).appendingPathComponent("pending-resets.lock")
            let descriptor = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { throw StoreError.lockFailed }
            var info = stat()
            guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                close(descriptor)
                throw StoreError.lockFailed
            }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                throw StoreError.busy
            }
            fd = descriptor
        }
        deinit { flock(fd, LOCK_UN); close(fd) }
    }

    static func loadChecked(dir: String) throws -> [String: Entry] {
        let path = (dir as NSString).appendingPathComponent("pending-resets.json")
        guard let data = try GLMPrivateFile.readIfPresent(URL(fileURLWithPath: path)) else { return [:] }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StoreError.invalidData
        }
        var out: [String: Entry] = [:]
        for (type, value) in obj {
            guard ["FIVE_HOUR", "WEEK"].contains(type),
                  let entry = value as? [String: Any],
                  let key = entry["key"] as? String, isValidKey(key),
                  !out.values.contains(where: { $0.key == key }),
                  let number = entry["at"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue > 0 else { throw StoreError.invalidData }
            let at = number.doubleValue
            let owner: String?
            if let value = entry["owner"] {
                guard let value = value as? String, !value.isEmpty else { throw StoreError.invalidData }
                owner = value
            } else { owner = nil }
            out[type] = Entry(key: key, createdAt: Date(timeIntervalSince1970: at), owner: owner)
        }
        return out
    }

    static func saveChecked(_ keys: [String: Entry], dir: String) throws {
        var obj: [String: [String: Any]] = [:]
        var seen = Set<String>()
        for (type, e) in keys {
            guard ["FIVE_HOUR", "WEEK"].contains(type), isValidKey(e.key), seen.insert(e.key).inserted,
                  e.createdAt.timeIntervalSince1970.isFinite, e.createdAt.timeIntervalSince1970 > 0,
                  e.owner?.isEmpty != true else { throw StoreError.invalidData }
            var item: [String: Any] = ["key": e.key, "at": e.createdAt.timeIntervalSince1970]
            if let owner = e.owner { item["owner"] = owner }
            obj[type] = item
        }
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted])
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try GLMPrivateFile.write(data, to: URL(fileURLWithPath: dir + "/pending-resets.json"))
    }

    // 启动时只读取诊断摘要。实际用卡必须用 loadChecked 处理损坏与读取失败。
    static func load(dir: String) -> [String: Entry] {
        (try? loadChecked(dir: dir)) ?? [:]
    }
}
