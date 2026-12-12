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

    enum Decision: Equatable { case create, retry, expired, unattributed, differentOwner }
    static func decision(_ entry: Entry?, owner: String, volatileSessionMatches: Bool,
                         now: Date = Date()) -> Decision {
        guard let entry else { return .create }
        if now.timeIntervalSince(entry.createdAt) >= retention { return .expired }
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
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let path = (dir as NSString).appendingPathComponent("pending-resets.lock")
            fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { throw StoreError.lockFailed }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                throw StoreError.busy
            }
        }
        deinit { flock(fd, LOCK_UN); close(fd) }
    }

    static func loadChecked(dir: String) throws -> [String: Entry] {
        let path = (dir as NSString).appendingPathComponent("pending-resets.json")
        var info = stat()
        if lstat(path, &info) != 0 {
            if errno == ENOENT { return [:] }
            throw StoreError.invalidData
        }
        // 禁止通过链接或特殊文件冒充状态文件。
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw StoreError.invalidData }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StoreError.invalidData
        }
        var out: [String: Entry] = [:]
        for (type, value) in obj {
            guard ["FIVE_HOUR", "WEEK"].contains(type),
                  let entry = value as? [String: Any],
                  let key = entry["key"] as? String, !key.isEmpty,
                  let number = entry["at"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite else { throw StoreError.invalidData }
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
        for (type, e) in keys {
            var item: [String: Any] = ["key": e.key, "at": e.createdAt.timeIntervalSince1970]
            if let owner = e.owner { item["owner"] = owner }
            obj[type] = item
        }
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted])
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: dir + "/pending-resets.json"), options: [.atomic])
    }

    // 启动时只读取诊断摘要。实际用卡必须用 loadChecked 处理损坏与读取失败。
    static func load(dir: String) -> [String: Entry] {
        (try? loadChecked(dir: dir)) ?? [:]
    }
}
