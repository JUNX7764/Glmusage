import Foundation
import Security

enum GLMKeychainClient {
    // 服务端失联后，调用方不能假定已经发出的写入/删除失败，也不能重放。
    static let unconfirmedWrite: OSStatus = Int32.min + 1

    static func validatedReply(_ reply: GLMKeychainReply, after action: GLMKeychainAction) -> GLMKeychainReply {
        if (action == .savePlan || action == .deletePlan) &&
            (reply.status == errSecNotAvailable || reply.status == GLMKeychainReply.guardFailed.status) {
            return GLMKeychainReply(status: unconfirmedWrite)
        }
        return reply
    }

    static func run(_ action: GLMKeychainAction, payload: Data? = nil) -> GLMKeychainReply {
        #if !GLM_KEYCHAIN_LAB
        guard !GLMPreviewMode.current.enabled, !CommandLine.arguments.contains("--self-test"),
              !CommandLine.arguments.contains("--peak-test") else { return .unavailable }
        #endif
        #if GLM_KEYCHAIN_XPC
        return request(action, payload: payload).reply
        #else
        return GLMKeychainBackend.run(action, payload: payload)
        #endif
    }

    #if GLM_KEYCHAIN_XPC
    // 调用方原有同步接口不变。一次调用只用一条连接，中断、超时或拒绝均不重放请求。
    private final class Response {
        let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var result: GLMKeychainReply?
        func complete(_ value: GLMKeychainReply) {
            lock.lock(); defer { lock.unlock() }
            guard result == nil else { return }
            result = value
            done.signal()
        }
        func wait(seconds: Int) -> GLMKeychainReply {
            guard done.wait(timeout: .now() + .seconds(seconds)) == .success else { return .unavailable }
            lock.lock(); defer { lock.unlock() }
            return result ?? .unavailable
        }
    }

    // 在已校验签名的同一连接上先做无数据握手，服务版本匹配后才允许发送保存请求。
    static func request(_ action: GLMKeychainAction?, payload: Data?) -> (reply: GLMKeychainReply, pid: Int32) {
        guard Bundle.main.bundleIdentifier == GLMKeychainPeer.host else { return (.unavailable, 0) }
        let connection = NSXPCConnection(serviceName: GLMKeychainPeer.service)
        defer { connection.invalidate() }
        guard GLMKeychainPeer.bind(connection, to: GLMKeychainPeer.service) else { return (.unavailable, 0) }
        connection.remoteObjectInterface = NSXPCInterface(with: GLMKeychainRPC.self)
        let handshake = Response(), result = Response()
        let fail: () -> Void = {
            handshake.complete(.unavailable)
            result.complete(.unavailable)
        }
        connection.interruptionHandler = { [weak connection] in connection?.invalidate(); fail() }
        connection.invalidationHandler = fail
        connection.resume()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in fail() }) as? GLMKeychainRPC else {
            return (.unavailable, 0)
        }
        proxy.hello { version, pid in
            guard version == GLMKeychainPeer.protocolVersion, pid > 0 else { fail(); return }
            handshake.complete(GLMKeychainReply(status: pid))
        }
        let pid = handshake.wait(seconds: 4).status
        guard pid > 0 else { return (.unavailable, 0) }
        guard let action else { return (GLMKeychainReply(status: errSecSuccess), pid) }
        proxy.perform(action.rawValue, payload: payload) { status, data in
            result.complete(GLMKeychainReply(status: status, data: status == errSecSuccess ? data : nil))
        }
        let reply = result.wait(seconds: action.interactive ? 180 : 5)
        return (validatedReply(reply, after: action), pid)
    }
    #endif
}
