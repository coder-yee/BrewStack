import Foundation
import XCTest
@testable import BrewCore

final class SiteTLSTests: XCTestCase {
    private let host = "tls.test"
    private var root: URL!
    private var ca: URL { root.appendingPathComponent("ca") }
    private var folder: URL { root.appendingPathComponent("certificates/" + host) }
    private var cert: URL { folder.appendingPathComponent("cert.pem") }
    private var key: URL { folder.appendingPathComponent("key.pem") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("dbb-tls-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    // Signing only, with an isolated temporary CA. No user trust changes or -install.
    private func issue(_ domains: [String]) throws {
        guard let prefix = Brew.detect()?.installed("mkcert") else { throw XCTSkip("mkcert unavailable") }
        let task = Process()
        task.executableURL = prefix.appendingPathComponent("bin/mkcert")
        task.arguments = ["-cert-file", cert.path, "-key-file", key.path, "-ecdsa"] + domains
        task.environment = ["CAROOT": ca.path, "HOME": root.path, "TRUST_STORES": "system", "PATH": "/usr/bin:/bin"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 0)
    }

    func testRejectsMissingOrInvalidFilesAndUnsafeNames() throws {
        XCTAssertFalse(SiteTLS.isTrusted(host: host, runtime: root))
        try Data("invalid certificate".utf8).write(to: cert)
        for name in [host, "..", "../tls.test", "localhost", "127.0.0.1", "*.test", "tls.test\nexample.test"] {
            XCTAssertFalse(SiteTLS.reusable(host: name, runtime: root, caRoot: ca))
            XCTAssertThrowsError(try SiteTLS.trustCommand(host: name, runtime: root))
        }
    }

    func testLocalhostCertificateRemainsReusableAfterRestart() throws {
        try issue(["localhost"])
        let destination = root.appendingPathComponent("certificates/localhost")
        try FileManager.default.moveItem(at: folder, to: destination)
        XCTAssertTrue(SiteTLS.reusable(host: "LOCALHOST", runtime: root, caRoot: ca))
    }

    func testSingleHostWithMatchingKeyAndCAProducesOnlyALeafTrustPlan() throws {
        try issue([host])
        XCTAssertTrue(SiteTLS.reusable(host: host.uppercased(), runtime: root, caRoot: ca))
        XCTAssertFalse(SiteTLS.reusable(host: host, runtime: root, caRoot: root.appendingPathComponent("missing")))
        XCTAssertFalse(SiteTLS.isTrusted(host: host, runtime: root))
        XCTAssertThrowsError(try SiteTLS.trustCommand(host: host, runtime: root))

        // Inspect the command only. Never invoke security add-trusted-cert.
        let plan = try SiteTLS.trustCommand(host: host, runtime: root, caRoot: ca)
        XCTAssertEqual(plan.executable.path, "/bin/sh")
        let script = plan.arguments[1]
        XCTAssertTrue(script.contains("/usr/bin/security add-trusted-cert -r trustAsRoot -p ssl -k"))
        XCTAssertFalse(script.contains(host))
        XCTAssertFalse(script.contains(" -d -r "))
        XCTAssertTrue(plan.arguments.last?.hasSuffix("/Library/Keychains/login.keychain-db") == true)
        let pem = try String(contentsOf: cert, encoding: .ascii)
        let encoded = pem.split(whereSeparator: \.isNewline).dropFirst().dropLast().joined()
        XCTAssertEqual(plan.arguments[3], encoded)
        XCTAssertFalse(plan.arguments.contains { $0.contains("rootCA") || $0.contains("key.pem") })
    }

    func testRejectsAdditionalNamesWrongNameAndReplacedKeys() throws {
        try issue([host, "other.test"])
        XCTAssertFalse(SiteTLS.reusable(host: host, runtime: root, caRoot: ca))
        try issue(["other.test"])
        XCTAssertFalse(SiteTLS.reusable(host: host, runtime: root, caRoot: ca))
        let oldKey = root.appendingPathComponent("old.pem")
        try FileManager.default.moveItem(at: key, to: oldKey)
        try issue([host])
        XCTAssertTrue(SiteTLS.reusable(host: host, runtime: root, caRoot: ca))
        try FileManager.default.removeItem(at: key)
        try FileManager.default.moveItem(at: oldKey, to: key)
        XCTAssertFalse(SiteTLS.reusable(host: host, runtime: root, caRoot: ca))
        XCTAssertThrowsError(try SiteTLS.trustCommand(host: host, runtime: root, caRoot: ca))
    }
}
