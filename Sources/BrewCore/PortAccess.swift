import Darwin
import Foundation
import PortClient

/// No credentials or authorization references are held by the app. Each service
/// launch asks the system broker for only the restricted loopback ports in use.
public enum PortAccess {
    public static let label = "com.coderyee.DBBrewServer.PortHelper"
    public static let ports = [80, 443]

    public static func requiresAccess(_ error: Int32) -> Bool {
        error == EACCES || error == EPERM
    }

    public static var required: Bool {
        ports.contains { requiresAccess(Loopback.listenError($0)) }
    }

    public static func needsHelp(_ web: Instance) -> Bool {
        web.engine == .nginx && web.listeningPorts.contains { ports.contains($0) && requiresAccess(Loopback.listenError($0)) }
    }

    public static func authorized() async -> Bool {
        let reply = await request(0)
        return reply.error == 0 && reply.fd == -1
    }

    private static func request(_ port: Int) async -> (error: Int32, fd: Int32) {
        await withCheckedContinuation { continuation in
            dbb_request_port(Int32(port)) { code, socket in
                continuation.resume(returning: (code, socket))
            }
        }
    }

    static func acquire(_ item: Instance) async throws -> [FileHandle] {
        var handles: [FileHandle] = []
        do {
            for port in item.listeningPorts {
                let error = Loopback.listenError(port)
                if error == 0 { continue }
                guard item.engine == .nginx, ports.contains(port), requiresAccess(error) else {
                    throw Loopback.problem(port, code: error)
                }
                let reply = await request(port)
                guard reply.error == 0, reply.fd >= 0 else {
                    if reply.error == EADDRINUSE { throw Loopback.problem(port, code: reply.error) }
                    throw Problem(tr("无法取得本机端口 \(port)。请在「设置」中授权或修复 80 / 443 端口权限。",
                                     "Cannot open local port \(port). Enable or repair access to ports 80 / 443 in Settings."))
                }
                handles.append(FileHandle(fileDescriptor: reply.fd, closeOnDealloc: true))
                try Task.checkCancellation()
            }
            return handles
        } catch {
            for file in handles { try? file.close() }
            throw error
        }
    }

    static func validate(_ handles: [FileHandle], for item: Instance) throws {
        guard !handles.isEmpty else { return }
        let invalid = Problem(tr("传入的本机监听端口无效。", "Invalid local listening socket."))
        guard item.engine == .nginx, handles.count <= 2 else { throw invalid }
        var remaining = Set(item.listeningPorts)
        for handle in handles {
            let fd = handle.fileDescriptor
            var address = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let status = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
            }
            var socketType: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            let flags = fcntl(fd, F_GETFL)
            guard status == 0, address.sin_family == sa_family_t(AF_INET),
                  address.sin_addr.s_addr == inet_addr("127.0.0.1"),
                  remaining.remove(Int(UInt16(bigEndian: address.sin_port))) != nil,
                  getsockopt(fd, SOL_SOCKET, SO_TYPE, &socketType, &length) == 0, socketType == SOCK_STREAM,
                  Darwin.listen(fd, SOMAXCONN) == 0,
                  flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw invalid }
        }
    }
}
