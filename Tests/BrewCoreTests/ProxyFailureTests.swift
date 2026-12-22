import XCTest
import BrewCore

final class ProxyFailureTests: XCTestCase {
    private let report = """
    Error: memcached: Failed to download resource "openssl@4.rb"
    Download failed: https://user:private-pass@raw.githubusercontent.com/Homebrew/core/openssl@4.rb?token=private-token
    curl: (7) Failed to connect to 127.0.0.1 port 1086 after 0 ms: Couldn't connect to server
    Error: Failed to download resource "openssl@4.rb"
    """

    @MainActor
    private func message(_ output: String, proxy: String? = "socks5h://127.0.0.1:1086",
                         previous: String = "", arguments: [String] = ["install", "--formula", "memcached"],
                         brewCommand: Bool = true) async throws -> String {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("代理 \(UUID())", isDirectory: true)
        let brewFile = root.appendingPathComponent("bin/brew")
        let binary = brewCommand ? brewFile : root.appendingPathComponent("bin/mkcert")
        let log = root.appendingPathComponent("run.log")
        try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let script = #"""
        #!/bin/sh
        set -eu
        echo "$1" >> "$0.calls"
        /bin/cat "$0.output" >&2
        exit 1
        """#
        try Data(script.utf8).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try Data(output.utf8).write(to: binary.appendingPathExtension("output"))
        try Data(previous.utf8).write(to: log)
        let brew = Brew(executable: brewFile).configured(network: BrewNetwork(proxy: proxy))
        do {
            try await Runner().execute(Command(binary, arguments), log: log, brew: brew)
            XCTFail("The fake process always fails")
            return ""
        } catch let problem as Problem {
            let calls = try String(contentsOf: binary.appendingPathExtension("calls"), encoding: .utf8)
            XCTAssertEqual(calls, arguments[0] + "\n", "A connection failure must not trigger a retry or a tap.")
            return problem.localizedDescription
        }
    }

    func testCompilerFailureExplainsTheProblemBeforeBrewSupportNotice() async throws {
        let report = """
        FAILED: mysql_file_imp.cc.o
        /tmp/mysql/sql/server_component/mysql_file_imp.cc:135:26: error: no member named 'nothrow' in namespace 'std'
        ninja: build stopped: subcommand failed.
        Warning: You are using macOS 13.
        This is a Tier 3 configuration:
        https://docs.brew.sh/Support-Tiers#tier-3
        Read the above document before opening any issues or PRs.
        """
        let result = try await message(report, proxy: nil, arguments: ["install", "--formula", "mysql"])
        XCTAssertTrue(result.contains("mysql_file_imp.cc:135:26: error:"))
        XCTAssertTrue(result.contains("nothrow"))
        XCTAssertFalse(result.contains("Tier 3"))
    }

    func testSOCKSFailureNamesTheProxyAndOneResourceWithoutSecrets() async throws {
        for arguments in [["install", "--formula", "memcached"], ["install", "--only-dependencies", "memcached"]] {
            let result = try await message(report, arguments: arguments)
            XCTAssertTrue(result.contains("SOCKS5"))
            XCTAssertTrue(result.contains("127.0.0.1:1086"))
            XCTAssertTrue(result.contains(tr("设置", "Settings")))
            XCTAssertEqual(result.components(separatedBy: "openssl@4.rb").count, 2)
            XCTAssertFalse(result.contains("private-"))
            XCTAssertFalse(result.contains("raw.githubusercontent.com"))
        }
    }

    func testDestinationDifferentPortDisabledProxyAndOtherExecutablesAreNotProxyFailures() async throws {
        let destination = report.replacingOccurrences(of: "127.0.0.1", with: "127.0.0.10")
        let port = report.replacingOccurrences(of: "port 1086", with: "port 10860")
        for result in [try await message(destination), try await message(port),
                       try await message(report, proxy: nil), try await message(report, brewCommand: false)] {
            XCTAssertFalse(result.contains("SOCKS5"))
            XCTAssertEqual(result.components(separatedBy: "openssl@4.rb").count, 2)
        }
    }

    func testOnlyCurrentAttemptIsDiagnosedAndURLsDoNotExposeCredentials() async throws {
        let result = try await message("Error: fetch https://foo:private-pass@example.org/a?token=private-token",
                                       previous: report)
        XCTAssertFalse(result.contains("SOCKS5"))
        XCTAssertFalse(result.contains("private-"))
        XCTAssertFalse(result.contains("openssl@4.rb"))
    }

    func testIPv6ConnectionFailureStopsInstallAndHidesProxyCredentials() async throws {
        let output = """
        This command requires the tap homebrew/core.
        curl: (7) Failed to connect to ::1 port 8888: Connection refused
        """
        let result = try await message(output, proxy: "https://alice:private-pass@[::1]:8888",
                                       arguments: ["install", "--formula", "--skip-link", "dbbrew/versions/nginx@1.25.2"])
        XCTAssertTrue(result.contains("HTTPS"))
        XCTAssertTrue(result.contains("[::1]:8888"))
        XCTAssertFalse(result.contains("alice"))
        XCTAssertFalse(result.contains("private-pass"))
    }
}
