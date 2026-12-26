import Foundation
import Darwin

enum GLMQuotaCycleStoreError: Error { case invalidPartition, unsafePath, invalidData, protectedFile }

final class GLMQuotaCycleStore {
    typealias Writer = (Data, URL) throws -> Void
    private enum FileVersion: Equatable {
        case missing
        case regular(dev: dev_t, ino: ino_t, mtimeSec: Int, mtimeNsec: Int, size: off_t)
    }

    private let root: URL
    private let writer: Writer
    private var protectedPartitions: Set<String> = []
    private var versions: [String: FileVersion] = [:]
    private var needsRecheck: Set<String> = []

    private static func fileVersion(atPath path: String) throws -> FileVersion {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return .missing }
            throw GLMQuotaCycleStoreError.unsafePath
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw GLMQuotaCycleStoreError.unsafePath }
        return .regular(
            dev: info.st_dev,
            ino: info.st_ino,
            mtimeSec: info.st_mtimespec.tv_sec,
            mtimeNsec: info.st_mtimespec.tv_nsec,
            size: info.st_size
        )
    }

    init(root: URL, writer: @escaping Writer = GLMQuotaCycleStore.writePrivateJSON) {
        self.root = root; self.writer = writer
    }
    private func location(_ partition: String) throws -> URL {
        guard partition.count == 64 && partition.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            throw GLMQuotaCycleStoreError.invalidPartition
        }
        let directory = root.appendingPathComponent(partition, isDirectory: true)
        let file = directory.appendingPathComponent("history-v1.json")
        for path in [root.path, directory.path] {
            var info = stat()
            if lstat(path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFDIR else { throw GLMQuotaCycleStoreError.unsafePath }
            } else if errno != ENOENT {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        return file
    }
    func isProtected(partition: String) -> Bool { protectedPartitions.contains(partition) }
    func load(partition: String) throws -> GLMQuotaCycleState {
        do {
            let file = try location(partition)
            let before = try Self.fileVersion(atPath: file.path)
            var state = GLMQuotaCycleState()
            if before != .missing {
                guard let data = try GLMPrivateFile.readIfPresent(file) else { throw GLMQuotaCycleStoreError.unsafePath }
                state = try JSONDecoder().decode(GLMQuotaCycleState.self, from: data)
                guard Self.validate(state) else { throw GLMQuotaCycleStoreError.invalidData }
            }
            guard before == (try Self.fileVersion(atPath: file.path)) else { throw GLMQuotaCycleStoreError.unsafePath }
            versions[partition] = before
            needsRecheck.remove(partition)
            return state
        } catch {
            protectedPartitions.insert(partition)
            throw error
        }
    }
    func save(_ state: GLMQuotaCycleState, partition: String) throws {
        let file = try location(partition)
        guard !protectedPartitions.contains(partition) else { throw GLMQuotaCycleStoreError.protectedFile }
        guard Self.validate(state) else { throw GLMQuotaCycleStoreError.invalidData }
        // 不另建常驻锁文件。只在同一分区的版本核对和写入期间持有目录锁。
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        // 其他进程可能写入了完全合法、但比本进程更新的历史。仅重新解码再覆盖仍会丢记录。
        let current: FileVersion
        do { current = try Self.fileVersion(atPath: file.path) }
        catch {
            protectedPartitions.insert(partition)
            throw error
        }
        if let previous = versions[partition], previous != current {
            protectedPartitions.insert(partition)
            throw GLMQuotaCycleStoreError.protectedFile
        }
        if versions[partition] == nil || needsRecheck.contains(partition) { _ = try load(partition: partition) }
        do {
            try writer(JSONEncoder().encode(state), file)
            versions[partition] = try Self.fileVersion(atPath: file.path)
        } catch {
            needsRecheck.insert(partition)
            throw error
        }
    }
    static func validate(_ state: GLMQuotaCycleState) -> Bool {
        guard state.schemaVersion == 1 else { return false }
        let records = state.closed + (state.current.map { [$0] } ?? [])
        guard Set(records.map(\.id)).count == records.count else { return false }
        for record in records {
            guard record.lastObservation.isValid, record.rollbackEvidence.allSatisfy({ $0.isValid }),
                  record.firstObservedAt.timeIntervalSince1970.isFinite,
                  record.expectedResetAt.timeIntervalSince1970.isFinite,
                  record.firstObservedAt <= record.lastObservation.observedAt,
                  record.expectedResetAt.timeIntervalSince1970 > 0,
                  record.boundaryLower.map({ $0.timeIntervalSince1970.isFinite }) ?? true,
                  record.boundaryUpper.map({ $0.timeIntervalSince1970.isFinite }) ?? true else { return false }
            if (record.boundaryLower == nil) != (record.boundaryUpper == nil) { return false }
            if let lower = record.boundaryLower, let upper = record.boundaryUpper,
               (lower != record.lastObservation.observedAt || lower > upper || record.end == nil) { return false }
            // Rolled-back candidates can occur after the last trusted balance. For a closed
            // record they must precede its boundary; for the live one, the latest accepted sample.
            let evidenceEnd = record.end == nil ? state.lastAcceptedObservedAt : record.boundaryUpper
            if !record.rollbackEvidence.allSatisfy({ observation in
                observation.observedAt >= record.firstObservedAt &&
                evidenceEnd.map { observation.observedAt <= $0 } == true
            }) { return false }
        }
        guard state.closed.allSatisfy({ $0.end != nil }), state.current?.end == nil else { return false }
        for (previous, next) in zip(records, records.dropFirst()) {
            guard previous.lastObservation.observedAt <= next.firstObservedAt else { return false }
        }
        if let pending = state.pending {
            guard pending.baselineID == state.current?.id && pending.first.isValid,
                  state.current.map({ pending.first.observedAt >= $0.lastObservation.observedAt }) ?? false,
                  state.lastRequestStartedAt.map({ pending.first.requestStartedAt <= $0 }) ?? true,
                  state.lastAcceptedObservedAt.map({ pending.first.observedAt <= $0 }) ?? true else { return false }
        }
        if let time = state.lastRequestStartedAt, !time.timeIntervalSince1970.isFinite { return false }
        if let time = state.lastAcceptedObservedAt, !time.timeIntervalSince1970.isFinite { return false }
        if let request = state.lastRequestStartedAt, let observed = state.lastAcceptedObservedAt, request > observed { return false }
        for (key, operation) in state.operations {
            guard key == operation.operationHash && key.count == 64 && key.allSatisfy({ "0123456789abcdef".contains($0) }),
                  operation.originalRequestedAt.timeIntervalSince1970.isFinite,
                  (operation.result != .confirmedUsed || operation.responseAt != nil),
                  operation.baselineCycleID.map({ id in records.contains { $0.id == id } }) ?? true,
                  operation.responseAt.map({ $0.timeIntervalSince1970.isFinite && $0 >= operation.originalRequestedAt }) ?? true else { return false }
        }
        return true
    }
    static func writePrivateJSON(_ data: Data, to destination: URL) throws {
        let fm = FileManager.default
        let dir = destination.deletingLastPathComponent(), root = dir.deletingLastPathComponent()
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        try GLMPrivateFile.write(data, to: destination)
    }
}
