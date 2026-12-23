import Foundation
import Security

private final class Service: NSObject, NSXPCListenerDelegate, GLMKeychainRPC {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid(),
              GLMKeychainPeer.bind(connection, to: GLMKeychainPeer.host) else { return false }
        connection.exportedInterface = NSXPCInterface(with: GLMKeychainRPC.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func hello(_ reply: @escaping (Int32, Int32) -> Void) {
        reply(GLMKeychainPeer.protocolVersion, getpid())
    }

    func perform(_ operation: Int32, payload: Data?, reply: @escaping (Int32, Data?) -> Void) {
        guard let action = GLMKeychainAction(rawValue: operation) else {
            reply(errSecParam, nil)
            return
        }
        let result = GLMKeychainBackend.run(action, payload: payload)
        reply(result.status, result.data)
    }
}

guard Bundle.main.bundleIdentifier == GLMKeychainPeer.service else { exit(1) }
private let service = Service()
private let listener = NSXPCListener.service()
listener.delegate = service
listener.resume()
