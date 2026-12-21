import XCTest
import BrewCore
@testable import DBBrewServer

final class PortStateTests: XCTestCase {
    func testFirstRunAndReuseCheckTheActualHelper() async {
        let direct = await PortState.inspect(installed: false, required: false) { XCTFail(); return false }
        let first = await PortState.inspect(installed: false, required: true) { XCTFail(); return true }
        let approved = await PortState.inspect(installed: true, required: true) { true }
        let stale = await PortState.inspect(installed: true, required: true) { false }
        XCTAssertEqual(direct, .direct)
        XCTAssertEqual(first, .pending)
        XCTAssertEqual(approved, .granted)
        XCTAssertEqual(stale, .repair)
        XCTAssertTrue(first.needsApproval && stale.needsApproval)
        XCTAssertFalse(approved.needsApproval || direct.needsApproval)
    }

    @MainActor
    func testMissingBrokerDoesNotGiveAFalseGrant() async throws {
        guard !PortInstaller.installed else { throw XCTSkip("A system port helper is already installed") }
        let granted = await PortAccess.authorized()
        XCTAssertFalse(granted)
    }

    func testAppleScriptCompilesWithoutRunningTheAuthorizationRequest() throws {
        let data = Data("test".utf8)
        let cmd = try PortInstaller.plan(remove: false, uid: 501, signature: String(repeating: "a", count: 40),
                                         helper: data, expected: PortInstaller.digest(data))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
        compiler.arguments = ["-o", dir.appendingPathComponent("test.scpt").path, "-e", cmd.arguments[1]]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0)
    }

    func testOnlyPermissionErrorsCanRequestAHelper() {
        XCTAssertTrue(PortAccess.requiresAccess(EACCES))
        XCTAssertTrue(PortAccess.requiresAccess(EPERM))
        XCTAssertFalse(PortAccess.requiresAccess(EADDRINUSE))
        XCTAssertFalse(PortAccess.requiresAccess(0))
        XCTAssertEqual(PortAccess.ports, [80, 443])
        XCTAssertFalse(PortAccess.needsHelp(Instance(engine: .redis, name: "Cache", port: 80)))
        XCTAssertFalse(PortAccess.needsHelp(Instance(engine: .nginx, name: "Web", port: 8000)))
    }

    @MainActor
    func testRevokingWhileHTTPIsRunningIsRejectedBeforeAnySystemAction() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = Store(root: root, detectBrew: { nil })
        let site = Instance(engine: .nginx, name: "Web", port: 80)
        store.workspace = Workspace(instances: [site])
        store.active = [site.id]
        do {
            try await store.changePortAccess(.revoke)
            XCTFail("Expected a running-site warning")
        } catch { XCTAssertTrue(error.localizedDescription.contains("80")) }
        XCTAssertNil(store.busy)
    }
}
