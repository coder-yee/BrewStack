import XCTest
import BrewCore

final class HistoryInstallTests: XCTestCase {
    private let missingCore = """
    ==> Extracting php@8.5.12 into example/versions...
    Error: No available formula with the name "homebrew/core/php".
    This command requires the tap homebrew/core.
    If you trust this tap, tap it explicitly and then try again:
      brew tap homebrew/core
    """

    // Keep Runner's actual process spawning and append-only log. The executable
    // only records argv and emits fixture diagnostics, never delegating to brew.
    @MainActor
    private func run(_ arguments: [String], output: String, previous: String = "",
                     initialStatus: Int = 1, tapStatus: Int = 0, retryStatus: Int = 0)
        async throws -> (succeeded: Bool, calls: [[String]]) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("版本修复 \(UUID())")
        let binary = root.appendingPathComponent("bin/brew")
        let log = root.appendingPathComponent("Homebrew.log")
        try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let script = #"""
        #!/bin/sh
        set -eu
        printf '%s\t' "$@" >> "$0.calls"
        printf '\n' >> "$0.calls"
        if [ "$1" = tap ]; then
            [ ! -e "$0.tapped" ] || exit 90
            : > "$0.tapped"
            exit \#(tapStatus)
        fi
        if [ -e "$0.attempted" ]; then
            [ ! -e "$0.retried" ] || exit 91
            : > "$0.retried"
            /bin/cat "$0.output" >&2
            exit \#(retryStatus)
        fi
        : > "$0.attempted"
        /bin/cat "$0.output" >&2
        exit \#(initialStatus)
        """#
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try Data(output.utf8).write(to: binary.appendingPathExtension("output"))
        try Data(previous.utf8).write(to: log)
        let brew = Brew(executable: binary)
        let succeeded: Bool
        do {
            try await Runner().execute(Command(binary, arguments), log: log, brew: brew)
            succeeded = true
        } catch is Problem {
            succeeded = false
        }
        let commands = try String(contentsOf: binary.appendingPathExtension("calls"), encoding: .utf8)
        return (succeeded, commands.split(separator: "\n").map { $0.split(separator: "\t").map(String.init) })
    }

    func testMissingCoreInstallsTapThenRetriesTheExactPHPRelease() async throws {
        let output = missingCore + "\n" + String(repeating: "  from /Homebrew/Library/Homebrew/brew.rb\n", count: 12)
        let result = try await run(["version-install", "php@8.5.12"], output: output)
        XCTAssertEqual(result.calls, [
            ["version-install", "php@8.5.12"],
            ["tap", "--force", "homebrew/core"],
            ["version-install", "php@8.5.12"]
        ])
        XCTAssertTrue(result.succeeded)
    }

    func testShallowCoreRetriesWithoutFallingBackToCurrentNginx() async throws {
        let result = try await run(["version-install", "nginx@1.26.3"],
                                   output: "Error: Could not find nginx but homebrew/core is a shallow clone!")
        XCTAssertEqual(result.calls, [
            ["version-install", "nginx@1.26.3"],
            ["tap", "--force", "homebrew/core"],
            ["version-install", "nginx@1.26.3"]
        ])
        XCTAssertTrue(result.succeeded)
    }

    func testTapFailureStopsBeforeRetry() async throws {
        let result = try await run(["version-install", "php@8.5.12"], output: missingCore, tapStatus: 17)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.calls, [["version-install", "php@8.5.12"], ["tap", "--force", "homebrew/core"]])
    }

    func testSameErrorOnRetryIsSurfacedWithoutAnotherRepair() async throws {
        let result = try await run(["version-install", "php@8.5.12"], output: missingCore, retryStatus: 1)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.calls, [
            ["version-install", "php@8.5.12"],
            ["tap", "--force", "homebrew/core"],
            ["version-install", "php@8.5.12"]
        ])
    }

    func testPreviousFailureInTheSameLogDoesNotTriggerATap() async throws {
        let result = try await run(["version-install", "php@8.5.12"], output: "Error: build failed", previous: missingCore)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.calls, [["version-install", "php@8.5.12"]])
    }

    func testOtherErrorsDoNotChangeTaps() async throws {
        for message in ["Error: This command requires the tap vendor/tools.",
                        "Error: Could not find php! The formula or version may not have existed.",
                        "Error: Download failed for homebrew/core/php"] {
            let result = try await run(["version-install", "php@8.5.12"], output: message)
            XCTAssertFalse(result.succeeded, message)
            XCTAssertEqual(result.calls, [["version-install", "php@8.5.12"]], message)
        }
    }

    func testSuccessfulVersionInstallNeverTriggersRecovery() async throws {
        let result = try await run(["version-install", "php@8.5.12"], output: missingCore, initialStatus: 0)
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.calls, [["version-install", "php@8.5.12"]])
    }

    func testOrdinaryInstallsAndUnrelatedArgumentsCannotTriggerCoreRepair() async throws {
        for arguments in [["install", "--formula", "php@8.5"],
                          ["version-install", "php@8.5"],
                          ["version-install", "vendor/tools/php@8.5.12"],
                          ["version-install", "unknown@8.5.12"],
                          ["version-install", "php@8.5.12", "extra"]] {
            let result = try await run(arguments, output: missingCore)
            XCTAssertFalse(result.succeeded, arguments.description)
            XCTAssertEqual(result.calls, [arguments])
        }
    }
}
