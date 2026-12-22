import XCTest
@testable import BrewCore

final class HistoryInstallTests: XCTestCase {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let revision = String(repeating: "a", count: 40)
    private let digest = String(repeating: "b", count: 64)
    private let target = "nginx@1.25.2"
    private var file: URL { root.appendingPathComponent("Library/Taps/dbbrew/homebrew-versions/Formula/\(target).rb") }
    private var brew: Brew {
        Brew(executable: root.appendingPathComponent("bin/brew"), network: BrewNetwork(proxy: "http://127.0.0.1:8080"))
    }
    private var curl: URL { root.appendingPathComponent("bin/curl") }

    private func put(_ value: String, _ path: String) throws {
        try Data(value.utf8).write(to: root.appendingPathComponent("bin/" + path))
    }

    private func calls(_ tool: String) -> [String] {
        let data = try? String(contentsOf: root.appendingPathComponent("bin/\(tool).log"))
        return data?.split(separator: "\n").map(String.init) ?? []
    }

    private var source: String {
        """
        class Nginx < Formula
          url "https://nginx.org/download/nginx-1.25.2.tar.gz"
          sha256 "\(digest)"

          bottle do
            sha256 arm64_ventura: "\(digest)"
          end

          def install
            system "make", "install"
          end
        end

        """
    }

    override func setUpWithError() throws {
        try fm.createDirectory(at: curl.deletingLastPathComponent(), withIntermediateDirectories: true)
        try put(#"""
        #!/bin/sh
        set -eu
        printf '%s\n' "$*" >> "$0.log"
        case "$1" in
          search) echo nginx ;;
          info) echo '{"formulae":[{"name":"nginx","full_name":"nginx","tap":"homebrew/core","versions":{"stable":"1.31.11"}}]}' ;;
          tap-new) mkdir -p "$(dirname "$0")/../Library/Taps/dbbrew/homebrew-versions/Formula" ;;
          install)
            if [ -f "$0.failure" ]; then cat "$0.failure" >&2; exit 1; fi ;;
          *) exit 99 ;;
        esac
        """#, "brew")
        try put(#"""
        #!/bin/sh
        set -eu
        for url do :; done
        printf '%s\n' "$url" >> "$0.log"
        [ "$1" = "-q" ]
        case "$*" in *"--proxy http://127.0.0.1:8080"*) ;; *) exit 91 ;; esac
        case "$url" in
          https://api.github.com/repos/Homebrew/homebrew-core/commits\?*)
            if [ -f "$0.offline" ]; then exit 22; fi
            case "$url" in
              *path=Formula/nginx.rb*) if [ -f "$0.legacy" ]; then cat "$0.legacy"; exit; fi ;;
            esac
            cat "$0.commits" ;;
          https://api.github.com/repos/Homebrew/homebrew-core/contents/*)
            case "$*" in *"application/vnd.github.raw+json"*) ;; *) exit 92 ;; esac
            cat "$0.formula" ;;
          *) exit 93 ;;
        esac
        """#, "curl")
        for tool in [curl, brew.executable] {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        }
        try put(#"[{"sha":"\#(revision)","commit":{"message":"nginx 1.25.2 (#123)"}}]"#, "curl.commits")
        try put(source, "curl.formula")
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    @MainActor private func run(_ command: Command) async throws {
        try await Runner(historyCurl: curl).execute(command, log: root.appendingPathComponent("log"), brew: brew)
    }

    @MainActor private func expectFailure(_ command: Command) async throws {
        do {
            try await run(command)
            XCTFail("Unexpected success")
        } catch is Problem {}
    }

    @MainActor func testExactCommitFetchesOneFormulaAndReusesItOffline() async throws {
        let plan = try await brew.protectedInstallationPlan(target)
        XCTAssertEqual(plan.map(\.arguments), [["install", "--formula", "--skip-link", "dbbrew/versions/" + target]])
        let command = try XCTUnwrap(plan.first)
        try await run(command)
        let formula = try String(contentsOf: file)
        XCTAssertTrue(formula.hasPrefix("class NginxAT1252 < Formula\n"))
        XCTAssertTrue(formula.contains(digest))
        XCTAssertFalse(formula.contains("bottle"))
        XCTAssertFalse(formula.contains("arm64_ventura"))
        XCTAssertTrue(formula.contains("def install"))
        try put("", "curl.offline")
        try await run(command)
        let repo = "https://api.github.com/repos/Homebrew/homebrew-core/"
        XCTAssertEqual(calls("curl"), [repo + "commits?path=Formula/n/nginx.rb&per_page=100",
                                       repo + "contents/Formula/n/nginx.rb?ref=" + revision])
        XCTAssertEqual(calls("brew").map { $0.split(separator: " ")[0] }, ["search", "info", "tap-new", "install", "install"])
        XCTAssertEqual(calls("brew").last, "install --formula --skip-link dbbrew/versions/" + target)
    }

    @MainActor func testUnavailableOrInvalidCommitNeverRunsBrew() async throws {
        let command = try XCTUnwrap(brew.install(target).first)
        for payload in ["[]", "invalid", #"{"message":"API rate limit exceeded"}"#,
                        #"[{"sha":"../main","commit":{"message":"nginx 1.25.2"}}]"#,
                        #"[{"sha":"\#(revision)","commit":{"message":"nginx 1.25.20"}}]"#] {
            try put(payload, "curl.commits")
            try await expectFailure(command)
        }
        try put("", "curl.offline")
        try await expectFailure(command)
        XCTAssertTrue(calls("curl").allSatisfy { $0.contains("/commits?path=") })
        XCTAssertTrue(calls("brew").isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: file.path))
    }

    @MainActor func testOlderPathUsesTheSamePinnedRevisionWithoutDownloadingOtherFiles() async throws {
        try put(#"[{"sha":"\#(revision)","commit":{"message":"nginx 1.25.2"}}]"#, "curl.legacy")
        try put(#"[{"sha":"\#(revision)","commit":{"message":"nginx: rebuild"}}]"#, "curl.commits")
        try await run(XCTUnwrap(brew.install(target).first))
        let repo = "https://api.github.com/repos/Homebrew/homebrew-core/"
        XCTAssertEqual(calls("curl"), [repo + "commits?path=Formula/n/nginx.rb&per_page=100",
                                       repo + "commits?path=Formula/nginx.rb&per_page=100",
                                       repo + "contents/Formula/nginx.rb?ref=" + revision])
        XCTAssertTrue(fm.fileExists(atPath: file.path))
    }

    func testOnlyTheExactReleaseCanBeRewritten() throws {
        let request = try HistoricalFormula(target)
        let versioned = try request.formula(Data(source.utf8))
        XCTAssertEqual(try request.formula(versioned, cached: true), versioned)
        for invalid in ["../nginx@1.25.2", "vendor/tap/nginx@1.25.2", "mongodb-community@7.0.1",
                        "nginx@1.25", "nginx@1.25.2?ref=main"] {
            XCTAssertThrowsError(try HistoricalFormula(invalid))
        }
        for invalid in [source.replacingOccurrences(of: "1.25.2", with: "1.25.2.3"),
                        source.replacingOccurrences(of: "https://", with: "http://"),
                        source.replacingOccurrences(of: "  url", with: "  version \"1.25.3\"\n  url"),
                        source.replacingOccurrences(of: "  bottle do", with: "  bottle :unneeded")] {
            XCTAssertThrowsError(try request.formula(Data(invalid.utf8)))
        }
    }

    @MainActor func testHistoryLookupIsBoundedEvenWithFullPages() async throws {
        let entries = Array(repeating: ["commit": ["message": "nginx: rebuild"]], count: 100)
        try JSONSerialization.data(withJSONObject: entries).write(to: curl.appendingPathExtension("commits"))
        try await expectFailure(XCTUnwrap(brew.install(target).first))
        XCTAssertEqual(calls("curl").count, 3)
        XCTAssertTrue(calls("curl").last?.hasSuffix("&page=3") == true)
        XCTAssertTrue(calls("brew").isEmpty)
    }

    @MainActor func testInvalidOrOversizedFormulaStopsBeforeTapOrInstall() async throws {
        let command = try XCTUnwrap(brew.install(target).first)
        for payload in [source.replacingOccurrences(of: "1.25.2", with: "1.25.20"),
                        source.replacingOccurrences(of: "Nginx", with: "Redis"),
                        source.replacingOccurrences(of: digest, with: "bad"),
                        source + String(repeating: " ", count: HistoricalFormula.maxBytes)] {
            try put(payload, "curl.formula")
            try await expectFailure(command)
        }
        XCTAssertTrue(calls("brew").isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: file.path))
    }

    @MainActor func testConflictingFileAndSymlinkAreNeverUsedOrOverwritten() async throws {
        let command = try XCTUnwrap(brew.install(target).first)
        try await run(command)
        try Data("existing user formula".utf8).write(to: file)
        try await expectFailure(command)
        XCTAssertEqual(try String(contentsOf: file), "existing user formula")
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: root.appendingPathComponent("missing"))
        try await expectFailure(command)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: file.path), root.appendingPathComponent("missing").path)
        XCTAssertEqual(calls("curl").count, 2)
        XCTAssertEqual(calls("brew").count, 2)
    }

    @MainActor func testMissingOrShallowCoreAndOtherFailuresNeverRetry() async throws {
        let command = try XCTUnwrap(brew.install(target).first)
        for output in ["This command requires the tap homebrew/core.",
                       "Error: Could not find nginx but homebrew/core is a shallow clone!", "Error: build failed"] {
            try put(output, "brew.failure")
            try await expectFailure(command)
        }
        XCTAssertEqual(calls("brew").map { $0.split(separator: " ")[0] }, ["tap-new", "install", "install", "install"])
        XCTAssertEqual(calls("curl").count, 2)
    }

    @MainActor func testLegacyCommandsCannotTriggerCoreDownloads() async throws {
        for args in [["version-install", target], ["extract", "--version=1.25.2", "nginx", "dbbrew/versions"],
                     ["tap", "--force", "homebrew/core"], ["tap", "Homebrew/homebrew-core"]] {
            try await expectFailure(Command(brew.executable, args))
        }
        XCTAssertTrue(calls("brew").isEmpty)
        XCTAssertTrue(calls("curl").isEmpty)
    }
}
