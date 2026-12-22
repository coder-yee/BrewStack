import XCTest
@testable import BrewCore

final class BrewNetworkTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private let mirrors = BrewNetwork(api: "https://mirror.invalid/api",
                                      bottles: "https://mirror.invalid/bottles",
                                      proxy: "socks5h://[::1]:1080")

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("Brew 网络 \(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    private func executable(_ name: String, _ script: String) throws -> URL {
        let file = root.appendingPathComponent("bin/\(name)")
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(("#!/bin/sh\nset -eu\n" + script + "\n").utf8).write(to: file)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    func testDefaultsInheritSettingsAndCustomBottlesClearOnlyConflictingOverrides() {
        let inherited = [
            "HOMEBREW_BOTTLE_DOMAIN": "https://old.invalid",
            "HOMEBREW_ARTIFACT_DOMAIN": "https://artifacts.invalid",
            "HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK": "1",
            "HOMEBREW_CORE_GIT_REMOTE": "https://git.invalid/Core.git",
            "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "http.version", "GIT_CONFIG_VALUE_0": "HTTP/2",
            "https_proxy": "http://127.0.0.1:8080", "NO_PROXY": "*"
        ]
        let direct = BrewNetwork().environment(inherited)
        XCTAssertNil(direct["https_proxy"])
        XCTAssertEqual(direct["NO_PROXY"], "*")
        XCTAssertEqual(direct["no_proxy"], "*")
        XCTAssertEqual(direct["HOMEBREW_BOTTLE_DOMAIN"], inherited["HOMEBREW_BOTTLE_DOMAIN"])
        let query = BrewNetwork(api: "https://example.invalid/api").environment(inherited)
        XCTAssertEqual(query["HOMEBREW_ARTIFACT_DOMAIN"], "https://artifacts.invalid")
        let changed = mirrors.environment(inherited)
        XCTAssertEqual(changed["HOMEBREW_BOTTLE_DOMAIN"], "https://mirror.invalid/bottles")
        XCTAssertEqual(changed["HOMEBREW_CORE_GIT_REMOTE"], "https://git.invalid/Core.git")
        XCTAssertEqual(changed["GIT_CONFIG_COUNT"], "2")
        XCTAssertEqual(changed["GIT_CONFIG_KEY_0"], "http.version")
        XCTAssertEqual(changed["GIT_CONFIG_KEY_1"], "http.proxy")
        XCTAssertEqual(changed["GIT_CONFIG_VALUE_1"], "socks5h://[::1]:1080")
        XCTAssertNil(changed["HOMEBREW_ARTIFACT_DOMAIN"])
        XCTAssertNil(changed["HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK"])
        XCTAssertNil(changed["NO_PROXY"])
    }

    func testBrewChildrenDoNotInheritOptOutOfAPIMode() {
        let brew = Brew(executable: root.appendingPathComponent("bin/brew"))
        let key = "HOMEBREW_NO_INSTALL_FROM_API"
        let env = [key: "1"]
        XCTAssertNil(brew.processEnvironment(forBrew: true, inherited: env)[key])
        XCTAssertEqual(brew.processEnvironment(forBrew: false, inherited: env)[key], "1")
    }

    @MainActor
    func testSearchAndInstallShareNetworkWithoutChangingOtherChildren() async throws {
        // Record the effective environment inside each child. No command delegates to the host brew.
        let script = #"""
        printf '%s\n' "$1" >> "$0.calls"
        [ "$HOMEBREW_API_DOMAIN" = 'https://mirror.invalid/api' ]
        [ "$HOMEBREW_BOTTLE_DOMAIN" = 'https://mirror.invalid/bottles' ]
        for value in "$http_proxy" "$https_proxy" "$all_proxy" "$HTTP_PROXY" "$HTTPS_PROXY" "$ALL_PROXY"; do
            [ "$value" = 'socks5h://[::1]:1080' ]
        done
        case "$1" in
          search) printf '%s\n' php ;;
          info) printf '%s\n' '{"formulae":[{"full_name":"php","versions":{"stable":"8.6.0"}}]}' ;;
          install) [ "$3" = "php" ] ;;
          *) exit 90 ;;
        esac
        """#
        let binary = try executable("brew", script)
        let original = Brew(executable: binary)
        let brew = original.configured(network: mirrors)
        let names = try await brew.search(.php)
        let entries = try await brew.details(names, for: .php)
        XCTAssertEqual(entries, [VersionEntry(formula: "php", version: "8.6.0")])
        let runner = Runner()
        let log = root.appendingPathComponent("log")
        for command in try brew.install("php") {
            try await runner.execute(command, log: log, brew: brew)
        }
        let calls = try String(contentsOf: binary.appendingPathExtension("calls"), encoding: .utf8)
        XCTAssertEqual(calls, "search\ninfo\ninstall\n")
        XCTAssertEqual(original.network, BrewNetwork())
        let other = try executable("mkcert", #"""
        [ "${HOMEBREW_API_DOMAIN-}" != "https://mirror.invalid/api" ]
        [ "${HOMEBREW_BOTTLE_DOMAIN-}" != "https://mirror.invalid/bottles" ]
        [ "${https_proxy-}" != "socks5h://[::1]:1080" ]
        """#)
        try await runner.execute(Command(other, ["-install"]), log: log, brew: brew)
    }

    func testGitHubQueryUsesExplicitProxyAndReturnsParsedVersions() async throws {
        let binary = try executable("curl", #"""
        [ "$1" = "-q" ]
        while [ "$#" -gt 0 ]; do
            case "$1" in
              --proxy) printf '%s\n' "$2" >> "$0.proxies"; shift ;;
              --noproxy) [ -z "$2" ]; shift ;;
              --max-time) [ "$2" = "8" ]; shift ;;
              https://api.github.com/repos/Homebrew/homebrew-core/commits\?path=Formula/n/nginx.rb\&per_page=100)
                printf '%s\n' '[{"commit":{"message":"nginx 1.26.3"}}]' ;;
              https://api.github.com/repos/mongodb/homebrew-brew/contents/Formula)
                printf '%s\n' '[{"name":"mongodb-community@8.0.rb","type":"file"}]' ;;
            esac
            shift
        done
        """#)
        let proxies = ["http://127.0.0.1:8080", "https://127.0.0.1:8888", "socks5h://[::1]:1080"]
        for proxy in proxies {
            let network = BrewNetwork(proxy: proxy)
            let env = network.environment(["no_proxy": "*", "https_proxy": "http://127.0.0.1:88"])
            XCTAssertEqual(env["https_proxy"], proxy)
            XCTAssertNil(env["no_proxy"])
            let result = try await RemoteVersions.fetch(for: .nginx, network: network, curl: binary)
            XCTAssertEqual(result, [VersionEntry(formula: "nginx@1.26.3", version: "1.26.3")])
        }
        let mongo = try await RemoteVersions.fetch(for: .mongodb, network: mirrors, curl: binary)
        XCTAssertEqual(mongo, [VersionEntry(formula: "mongodb-community@8.0")])
        let seen = try String(contentsOf: binary.appendingPathExtension("proxies"), encoding: .utf8)
        XCTAssertEqual(seen, proxies.joined(separator: "\n") + "\nsocks5h://[::1]:1080\n")
    }

    func testFailedProxyDoesNotSilentlyAcceptOutput() async throws {
        let binary = try executable("curl", #"""
        printf '%s\n' '[{"commit":{"message":"nginx 1.26.3"}}]'
        exit 5
        """#)
        do {
            _ = try await RemoteVersions.fetch(for: .nginx, network: mirrors, curl: binary)
            XCTFail("A failed transfer cannot provide a trusted version list")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotLoadFromNetwork)
        }
    }

    func testProxyOffExplicitlyRequestsDirectMetadataDownloads() async throws {
        let binary = try executable("curl", #"""
        [ "$1" = "-q" ]
        [ -z "${ALL_PROXY-}" ] && [ -z "${HTTPS_PROXY-}" ]
        while [ "$1" != "--proxy" ]; do shift; done
        [ -z "$2" ] && [ "$3" = "--noproxy" ] && [ "$4" = "*" ]
        echo '[{"commit":{"message":"php 8.5.12"}}]'
        """#)
        let result = try await RemoteVersions.fetch(for: .php, network: BrewNetwork(), curl: binary)
        XCTAssertEqual(result, [VersionEntry(formula: "php@8.5.12", version: "8.5.12")])
    }
}
