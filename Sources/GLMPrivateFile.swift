import Foundation
import Darwin

/// 在目标目录内创建仅当前用户可读写的临时文件，写完后再原子替换。
/// 防重和历史记录在替换前还要等待落盘。诊断快照可由后续心跳重建。
enum GLMPrivateFile {
    /// 只把文件不存在当作空库。校验已打开的描述符，不跟随链接或阻塞等待管道。
    static func readIfPresent(_ url: URL) throws -> Data? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try handle.readToEnd() ?? Data()
    }

    static func write(_ data: Data, to destination: URL, synchronize: Bool = true) throws {
        let tmp = destination.deletingLastPathComponent().appendingPathComponent(".glm-\(UUID().uuidString).tmp")
        let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            if synchronize { try handle.synchronize() }
            try handle.close()
            guard Darwin.rename(tmp.path, destination.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }
}
