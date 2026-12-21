import Darwin
import XCTest
@testable import BrewCore

/// Exercise the real nginx -t and launch path with unprivileged loopback sockets.
/// These tests never register a helper, bind privileged ports, or change the trust store.
final class PortHandoffTests: XCTestCase {
    private let host = "handoff.test"

    private func listener() throws -> (handle: FileHandle, port: Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Problem("socket: \(errno)") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(address.sin_len)
        var yes: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw Problem("setsockopt: \(errno)")
        }
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, size) == 0 && listen(fd, 128) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        guard bound else { throw Problem("loopback listener: \(errno)") }
        // Leave the socket blocking. Runner must set O_NONBLOCK for nginx's kqueue worker.
        return (handle, Int(address.sin_port.bigEndian))
    }

    private func request(port: Int, tls: Bool, root: URL) throws -> String {
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        curl.arguments = ["-q", "--fail", "--silent", "--insecure", "--noproxy", "*", "--max-time", "4",
                          "--resolve", "\(host):\(port):127.0.0.1", "\(tls ? "https" : "http")://\(host):\(port)/index.html"]
        let output = Pipe()
        curl.standardOutput = output
        try curl.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        curl.waitUntilExit()
        guard curl.terminationStatus == 0 else { throw Problem("curl: \(curl.terminationStatus) on \(port)") }
        return String(decoding: data, as: UTF8.self)
    }

    @MainActor
    private func exercise(tls: Bool, invalid: Bool = false) async throws {
        guard let brew = Brew.detect(), let prefix = brew.installed("nginx") else {
            throw XCTSkip("No local Homebrew Nginx")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dbbrew-handoff-\(UUID())")
        let folder = root.appendingPathComponent("site")
        let runtime = root.appendingPathComponent("run")
        let log = root.appendingPathComponent("service.log")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let token = UUID().uuidString
        try Data(token.utf8).write(to: folder.appendingPathComponent("index.html"))
        if tls {
            let certs = runtime.appendingPathComponent("certificates/" + host)
            try fm.createDirectory(at: certs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try await Runner().execute(Command(URL(fileURLWithPath: "/usr/bin/openssl"), [
                "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=" + host,
                "-keyout", certs.appendingPathComponent("key.pem").path,
                "-out", certs.appendingPathComponent("cert.pem").path
            ]), log: log, brew: brew)
        }
        let listeners = try (0..<(tls ? 2 : 1)).map { _ in try listener() }
        let handles = listeners.map { $0.handle }
        defer { for handle in handles { try? handle.close() } }
        var web = Instance(engine: .nginx, name: "Handoff", port: listeners[0].port,
                           tlsPort: tls ? listeners[1].port : 443)
        web.sites = [Site(host: host, root: folder.path, php: "", https: tls)]
        let plan = try Web.nginx(prefix: prefix, runtime: runtime, sites: web.sites,
                                 http: web.port, https: web.tlsPort, phpPorts: [:], mkcert: nil)
        XCTAssertEqual(plan.setup.last?.arguments.last, "-t")
        if invalid {
            try Data("this_directive_does_not_exist;\n".utf8).write(to: runtime.appendingPathComponent("nginx.conf"))
        }
        let runner = Runner()
        do {
            try await runner.start(web, plan: plan, log: log, brew: brew, inherited: handles)
            if invalid {
                XCTFail("nginx -t accepted an invalid config")
            } else {
                XCTAssertEqual(runner.active, [web.id])
                XCTAssertTrue(Log.tail(log).contains("test is successful"), Log.tail(log))
                for index in [0, tls ? 1 : 0, 0] {
                    let body = try request(port: listeners[index].port, tls: index == 1, root: root)
                    XCTAssertEqual(body, token)
                }
                // The app has already closed the helper's descriptors. HUP must
                // keep both master listeners, including when no site is enabled.
                let pid = runtime.appendingPathComponent("nginx.pid")
                let master = try String(contentsOf: pid)
                for enabled in [false, true] {
                    web.sites[0].isEnabled = enabled
                    let reload = try Web.nginx(prefix: prefix, runtime: runtime, sites: web.sites,
                                               http: web.port, https: web.tlsPort, phpPorts: [:], mkcert: nil, reloading: true)
                    XCTAssertTrue(reload.setup.isEmpty)
                    try await runner.reloadNginx(web)
                    XCTAssertEqual(try String(contentsOf: pid), master)
                    for (index, port) in web.listeningPorts.enumerated() {
                        XCTAssertTrue(Loopback.available(port))
                        if enabled {
                            XCTAssertEqual(try request(port: port, tls: index == 1, root: root), token)
                        } else {
                            XCTAssertThrowsError(try request(port: port, tls: index == 1, root: root))
                        }
                    }
                }
            }
            try await runner.stop(web)
        } catch {
            try? await runner.stop(web)
            guard invalid else { throw error }
            XCTAssertTrue(Log.tail(log).contains("this_directive_does_not_exist"), Log.tail(log))
        }
        XCTAssertTrue(runner.active.isEmpty)
        // Rebind while retaining the Swift handles to detect leaks on success and setup failure.
        XCTAssertNoThrow(try Loopback.check(web.listeningPorts))
    }

    @MainActor func testSingleHTTPListener() async throws { try await exercise(tls: false) }
    @MainActor func testHTTPAndHTTPSListeners() async throws { try await exercise(tls: true) }
    @MainActor func testFailedConfigCheckReleasesBothListeners() async throws {
        try await exercise(tls: true, invalid: true)
    }
}
