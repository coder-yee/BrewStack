import XCTest
import Darwin
import BrewCore
@testable import DBBrewServer

final class PortInstallerTests: XCTestCase {
    private let signature = String(repeating: "a", count: 40)
    private let first = Data("fixture v1".utf8)
    private let second = Data("fixture v2".utf8)
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("dbbrew-fixture-\(UUID())")
    private var helper: URL { root.appendingPathComponent("Fixture/PrivilegedHelperTools/" + PortInstaller.label) }
    private var job: URL { root.appendingPathComponent("Fixture/LaunchDaemons/" + PortInstaller.label + ".plist") }
    private var loaded: URL { root.appendingPathComponent("loaded") }
    private let fm = FileManager.default

    override func setUpWithError() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: job.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o755])
    }

    override func tearDownWithError() throws {
        if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
    }

    func testPlansValidateCallerAndPayloadBeforeAuthorization() throws {
        let digest = PortInstaller.digest(first)
        for uid: uid_t in [0, 500, .max] {
            XCTAssertThrowsError(try PortInstaller.plan(remove: false, uid: uid, signature: signature,
                                                        helper: first, expected: digest))
        }
        for value in ["", signature + "\n", signature + ";", String(repeating: "z", count: 40)] {
            XCTAssertThrowsError(try PortInstaller.plan(remove: true, uid: 501, signature: value,
                                                        helper: Data(), expected: nil))
        }
        for payload in [Data(), Data(repeating: 0, count: 300_000)] {
            XCTAssertThrowsError(try PortInstaller.plan(remove: false, uid: 501, signature: signature,
                                                        helper: payload, expected: PortInstaller.digest(payload)))
        }
        XCTAssertThrowsError(try PortInstaller.plan(remove: false, uid: 501, signature: signature,
                                                    helper: second, expected: digest))
        let plan = try PortInstaller.plan(remove: false, uid: 501, signature: signature, helper: first, expected: digest)
        XCTAssertEqual(plan.executable.path, "/usr/bin/osascript")
        XCTAssertEqual(plan.arguments.last, first.base64EncodedString())
        XCTAssertTrue(plan.arguments.contains { $0.contains("DBBrew install 501 \(signature) \(digest)") })
        let removal = try PortInstaller.plan(remove: true, uid: 501, signature: signature, helper: Data(), expected: nil)
        XCTAssertTrue(removal.arguments.contains { $0.contains("DBBrew remove 501 \(signature)") })
        // The returned AppleScript commands are inspected only. Never execute them.
    }

    /// Run only the installer's shell body under a private working directory.
    /// All job management, ownership and signing operations are test doubles.
    private func simulate(_ action: String, _ payload: Data, owner: String = "501", expected: String? = nil,
                          failure: String? = nil) throws {
        let body = PortInstaller.program
            .replacingOccurrences(of: "/Library", with: "Fixture")
            .replacingOccurrences(of: "/bin/launchctl", with: "mock_service")
            .replacingOccurrences(of: #"/usr/bin/stat -f %u "$1""#, with: "printf 0")
            .replacingOccurrences(of: "/usr/sbin/chown", with: ":")
            .replacingOccurrences(of: "/usr/bin/codesign", with: ":")
        guard !["/Library", "launchctl", "chown", "codesign", "osascript", "sudo"].contains(where: body.contains),
              body.contains("tools=Fixture/PrivilegedHelperTools\n"),
              body.contains("jobs=Fixture/LaunchDaemons\n"),
              body.contains("mock_service bootstrap"),
              PortInstaller.label.range(of: #"^[A-Za-z0-9.]+$"#, options: .regularExpression) != nil else {
            throw Problem("Installer changed. Review the offline fixture before running it.")
        }
        let stub = #"""
        [ -d ./Fixture/LaunchDaemons ] || exit 90
        mock_service() {
            case "$1" in
                print) [ -f loaded ] ;;
                bootout) /bin/rm -f loaded ;;
                bootstrap)
                    if [ -f fail_once ]; then
                        /bin/rm fail_once
                        echo 'mock bootstrap failure' >&2
                        return 19
                    fi
                    : > loaded ;;
                *) return 99 ;;
            esac
        }
        """#
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.environment = ["PATH": "/nonexistent", "HOME": root.path, "LC_ALL": "C"]
        process.currentDirectoryURL = root
        process.arguments = ["-c", stub + "\n" + body, "fixture", action, owner, signature,
                             expected ?? PortInstaller.digest(payload), payload.base64EncodedString()]
        let output = Pipe()
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let error = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if let failure {
            XCTAssertNotEqual(process.terminationStatus, 0)
            XCTAssertTrue(error.contains(failure), error)
        } else {
            XCTAssertEqual(process.terminationStatus, 0, error)
        }
    }

    func testInstallReplaceRollbackAndRemove() throws {
        try simulate("install", first)
        XCTAssertEqual(try Data(contentsOf: helper), first)
        let original = try Data(contentsOf: job)
        XCTAssertTrue(fm.fileExists(atPath: loaded.path))
        try Data().write(to: root.appendingPathComponent("fail_once"))
        try simulate("install", second, failure: "mock bootstrap failure")
        XCTAssertEqual(try Data(contentsOf: helper), first)
        XCTAssertEqual(try Data(contentsOf: job), original)
        XCTAssertTrue(fm.fileExists(atPath: loaded.path))
        try simulate("install", second)
        XCTAssertEqual(try Data(contentsOf: helper), second)
        XCTAssertNotEqual(try Data(contentsOf: job), original)
        try simulate("remove", Data())
        for file in [helper, job, loaded] { XCTAssertFalse(fm.fileExists(atPath: file.path)) }
    }

    func testRefusesConflictsAndTampering() throws {
        try simulate("install", first, expected: PortInstaller.digest(second), failure: "DBBrew: digest")
        XCTAssertFalse(fm.fileExists(atPath: helper.path))
        try simulate("install", first)
        try simulate("install", second, owner: "502", failure: "DBBrew: owner")
        try simulate("remove", Data(), owner: "502", failure: "DBBrew: owner")
        XCTAssertEqual(try Data(contentsOf: helper), first)
        let unrelated = Data("unmanaged executable".utf8)
        try unrelated.write(to: helper)
        try simulate("install", second, failure: "DBBrew: digest")
        XCTAssertEqual(try Data(contentsOf: helper), unrelated)
        XCTAssertTrue(fm.fileExists(atPath: loaded.path))
    }
}
