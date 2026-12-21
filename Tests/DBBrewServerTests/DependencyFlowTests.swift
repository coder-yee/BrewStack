import XCTest
import BrewCore
@testable import DBBrewServer

final class DependencyFlowTests: XCTestCase {
    @MainActor
    func testStartupAndRefreshStayReadOnlyUntilCurrentPlanIsConfirmed() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let executable = root.appendingPathComponent("prefix/bin/brew")
        try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let script = #"""
        #!/bin/sh
        set -eu
        case "$*" in
          'info --json=v2 --formula libevent')
            echo '{"formulae":[{"full_name":"libevent","tap":"homebrew/core","versions":{"stable":"2.1.13"}}]}' ;;
          'info --json=v2 --formula memcached')
            echo '{"formulae":[{"full_name":"memcached","tap":"homebrew/core","versions":{"stable":"1.6.47"}}]}' ;;
          'install --formula --only-dependencies --dry-run memcached')
            if [ ! -f "$0.confirmed" ]; then
              printf '%s\n' '==> Would install 1 dependency for memcached:' libevent
            fi ;;
          'install --formula --only-dependencies memcached') echo ok >> "$0.confirmed" ;;
          *) echo "$*" >> "$0.unexpected"; exit 2 ;;
        esac
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let workspace = Workspace(instances: [Instance(engine: .memcached, name: "Local Cache", port: 11211)])
        try workspace.save(to: root)
        let store = Store(root: root, detectBrew: { Brew(executable: executable) })
        await store.inspectDependencies()
        let plan = try XCTUnwrap(store.dependencyReport)
        XCTAssertEqual(plan.installs, ["libevent"])
        XCTAssertNil(store.busy)
        XCTAssertFalse(fm.fileExists(atPath: store.installLog.path))
        try store.save(Workspace())
        store.installDependencies(plan)
        XCTAssertNotNil(store.problem)
        store.problem = nil
        XCTAssertFalse(fm.fileExists(atPath: executable.path + ".confirmed"))
        try store.save(workspace)
        await store.inspectDependencies()
        store.installDependencies(try XCTUnwrap(store.dependencyReport))
        XCTAssertNotNil(store.busy)
        for _ in 0..<150 where store.busy != nil { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertNil(store.problem)
        XCTAssertNil(store.busy)
        XCTAssertEqual(try String(contentsOfFile: executable.path + ".confirmed"), "ok\n")
        store.requestDependencyCheck()
        await store.inspectDependencies()
        XCTAssertNil(store.dependencyReport)
        XCTAssertFalse(fm.fileExists(atPath: executable.path + ".unexpected"))
        XCTAssertTrue(store.active.isEmpty)
        XCTAssertEqual(try Workspace.load(from: root), workspace)
    }
}
