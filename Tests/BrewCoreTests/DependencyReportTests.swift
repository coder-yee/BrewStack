import XCTest
@testable import BrewCore

final class DependencyReportTests: XCTestCase {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var binary: URL { root.appendingPathComponent("bin/brew") }
    private var brew: Brew { Brew(executable: binary) }

    override func setUpWithError() throws {
        try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        // No fallback to a system executable. Record even forbidden commands so
        // failed side-effect attempts cannot disappear into a report issue.
        let script = #"""
        #!/bin/sh
        set -eu
        printf '%s\n' "$*" >> "$0.calls"
        [ "$HOMEBREW_NO_AUTO_UPDATE" = 1 ]
        [ "$HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK" = 1 ]
        [ "$HOMEBREW_NO_INSTALL_CLEANUP" = 1 ]
        [ "$HOMEBREW_NO_INSTALL_UPGRADE" = 1 ]
        [ -z "${HOMEBREW_FORCE_API_AUTO_UPDATE-}" ] || [ -e "$0.interactive" ]
        memcached='{
          "name":"memcached","full_name":"memcached","tap":"homebrew/core","disabled":false,
          "versions":{"stable":"1.6.47"},"dependencies":["openssl@4","libevent"],
          "build_dependencies":["pkgconf"],"recommended_dependencies":[],
          "urls":{"stable":{"url":"https://www.memcached.org/files/memcached-1.6.47.tar.gz",
            "checksum":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}
        }'
        libevent='{
          "name":"libevent","full_name":"libevent","tap":"homebrew/core","disabled":false,
          "versions":{"stable":"2.1.13"},"dependencies":["openssl@4"],
          "build_dependencies":["pkgconf"],"recommended_dependencies":[],
          "urls":{"stable":{"url":"https://github.com/libevent/libevent/releases/download/release-2.1.13-stable/libevent-2.1.13-stable.tar.gz",
            "checksum":"fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"}}
        }'
        case "$*" in
          "search --formula /"*"php"*/) printf '%s\n' php php@8.3 ;;
          "info --json=v2 --formula "*)
            shift 3
            printf '{"formulae":['
            sep=''
            for name in "$@"; do
              printf '%s' "$sep"
              sep=','
              full="$name"
              tap=homebrew/core
              case "$name" in
                memcached) printf '%s' "$memcached"; continue ;;
                libevent) printf '%s' "$libevent"; continue ;;
                php) version=8.6.0 ;;
                php@8.3) version=8.3.20 ;;
                php@8.1) tap=vendor/tools; full="$tap/$name"; version=8.1.32 ;;
                php@7.4) echo 'Error: Refusing to load formula from untrusted tap.' >&2; exit 1 ;;
                redis) version=8.6.4 ;;
                nginx) version=1.28.0 ;;
                mkcert) version=1.4.4 ;;
                libxml2) version=2.15.1 ;;
                nss) version=3.122 ;;
                openssl@4) version=4.0.4 ;;
                zlib) version=1.3.2 ;;
                *) exit 95 ;;
              esac
              printf '{"name":"%s","full_name":"%s","tap":"%s","versions":{"stable":"%s"},"disabled":false,"aliases":[],"oldnames":[]}' "$name" "$full" "$tap" "$version"
            done
            printf '],"casks":[]}\n' ;;
          "install --formula --only-dependencies --dry-run memcached")
            echo 'Warning: building from source' >&2
            printf '%s\n' '==> Would install 1 dependency for memcached:' libevent
            printf '%s\n' '==> Would upgrade 3 dependencies for memcached:' ca-certificates openssl@4 pkgconf ;;
          "install --formula --only-dependencies --dry-run redis")
            if [ -e "$0.changed" ]; then
              printf '%s\n' '==> Would install 1 dependency for redis:' zlib
            else
              printf '%s\n' '==> Would install 1 dependency for redis:' openssl@4
            fi ;;
          "install --formula --only-dependencies --dry-run php@8.1")
            printf '%s\n' '==> Would install 1 dependency for php@8.1:' libxml2 ;;
          "install --formula --only-dependencies --dry-run nginx") exit 0 ;;
          "install --formula --only-dependencies --dry-run mkcert")
            printf '%s\n' '==> Would install 1 dependency for mkcert:' nss ;;
          *) exit 95 ;;
        esac
        """#
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: root)
    }

    private func calls() throws -> [String] {
        let log = binary.appendingPathExtension("calls")
        guard fm.fileExists(atPath: log.path) else { return [] }
        return try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    private func assertReadOnlyQueries(file: StaticString = #filePath, line: UInt = #line) throws {
        for call in try calls() {
            let readOnly = call.hasPrefix("search --formula ") || call.hasPrefix("info --json=v2 --formula ")
                || call.hasPrefix("install --formula --only-dependencies --dry-run ")
            XCTAssertTrue(readOnly, "Unexpected brew operation: \(call)", file: file, line: line)
            if !call.hasPrefix("search ") {
                XCTAssertFalse(call.contains("/"), "Qualified arguments can implicitly trust a tap", file: file, line: line)
            }
        }
    }

    private func link(_ name: String, version: String, files: [String]) throws -> URL {
        let directory = root.appendingPathComponent("Cellar/\(name)/\(version)", isDirectory: true)
        for filename in files {
            let file = directory.appendingPathComponent(filename)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("existing".utf8).write(to: file)
            if filename.hasPrefix("bin/") {
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            }
        }
        try Data(#"{"source":{"tap":"homebrew/core"}}"#.utf8)
            .write(to: directory.appendingPathComponent("INSTALL_RECEIPT.json"))
        let alias = root.appendingPathComponent("opt/\(name)")
        try fm.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: directory)
        return alias
    }

    func testNoSavedServicesMakeNoBrewCalls() async throws {
        let workspace = Workspace()
        let report = try await brew.dependencyReport(for: workspace)
        XCTAssertEqual(report, DependencyReport())
        let commands = try await brew.confirmedDependencies(report, for: workspace)
        XCTAssertTrue(commands.isEmpty)
        XCTAssertEqual(try calls(), [])
    }

    func testConflictingUpgradesBlockInstallEvenWhenAMissingDependencyIsProposed() async throws {
        var php = Instance(engine: .php, name: "Legacy PHP", port: 9000)
        php.formula = "php@8.5.12"
        let workspace = Workspace(instances: [
            Instance(engine: .memcached, name: "Cache A", port: 11211),
            Instance(engine: .memcached, name: "Cache B", port: 11212),
            php
        ])
        let report = try await brew.dependencyReport(for: workspace)
        XCTAssertTrue(Set(report.installs).isSubset(of: ["libevent"]))
        XCTAssertEqual(report.upgrades, ["ca-certificates", "openssl@4", "pkgconf"])
        XCTAssertEqual(report.affected, ["memcached"])
        XCTAssertFalse(report.needsInstall)
        XCTAssertTrue(report.issues.contains { $0.contains("php@8.5.12") })
        let dryRun = "install --formula --only-dependencies --dry-run memcached"
        XCTAssertEqual(try calls().filter { $0 == dryRun }.count, 1)

        let commands = try await brew.confirmedDependencies(report, for: workspace)
        XCTAssertTrue(commands.isEmpty)
        try assertReadOnlyQueries()
    }

    func testMemcachedReusesCompatibleLibrariesWithoutUpgradingOrRelinking() async throws {
        let ssl = try link("openssl@4", version: "4.0.3", files: [
            "include/openssl/ssl.h", "lib/libssl.dylib", "lib/libcrypto.dylib"
        ])
        let pkg = try link("pkgconf", version: "3.0.8", files: ["bin/pkg-config"])
        let ca = try link("ca-certificates", version: "2026-09-25", files: ["share/ca-certificates/cacert.pem"])
        let links = [ssl, pkg, ca]
        let before = try links.map { try fm.destinationOfSymbolicLink(atPath: $0.path) }
        let workspace = Workspace(instances: [Instance(engine: .memcached, name: "Cache", port: 11211)])
        let report = try await brew.dependencyReport(for: workspace)
        XCTAssertTrue(report.needsInstall)
        XCTAssertEqual(report.installs, ["libevent"])
        XCTAssertTrue(report.upgrades.isEmpty)
        for label in ["openssl@4 4.0.3", "pkgconf 3.0.8", "ca-certificates 2026-09-25"] {
            XCTAssertTrue(report.reused.contains { $0.contains(label) }, "Missing reuse: \(label)")
        }
        let libevent = ["install", "--formula", "--skip-link", "dbbrew/local/dbbrew-libevent@2.1.13"]
        let memcached = ["install", "--formula", "--skip-link", "dbbrew/local/dbbrew-memcached@1.6.47"]
        let dependencies = try await brew.confirmedDependencies(report, for: workspace)
        XCTAssertEqual(dependencies.map(\.arguments), [libevent])
        XCTAssertEqual(dependencies.map(\.executable), [binary])
        try Data().write(to: binary.appendingPathExtension("interactive"))
        let service = try await brew.protectedInstallationPlan("memcached")
        XCTAssertEqual(service.map(\.arguments), [libevent, memcached])
        XCTAssertEqual(service.map(\.executable), [binary, binary])
        XCTAssertEqual(try links.map { try fm.destinationOfSymbolicLink(atPath: $0.path) }, before)
        try assertReadOnlyQueries()
    }

    func testChangesAfterReviewRequireNewApproval() async throws {
        let workspace = Workspace(instances: [Instance(engine: .redis, name: "Cache", port: 6379)])
        let approved = try await brew.dependencyReport(for: workspace)
        XCTAssertTrue(approved.needsInstall)
        XCTAssertEqual(approved.installs, ["openssl@4"])
        try Data().write(to: binary.appendingPathExtension("changed"))
        do {
            _ = try await brew.confirmedDependencies(approved, for: workspace)
            XCTFail("A changed dependency plan must not produce commands")
        } catch is Problem {}
        let dryRun = "install --formula --only-dependencies --dry-run redis"
        XCTAssertEqual(try calls().filter { $0 == dryRun }.count, 2)
        try assertReadOnlyQueries()
    }

    func testThirdPartyShortNamesMustResolveToTheRequestedTapWithoutTrustOrTapCalls() async throws {
        let services = ["php@7.4", "php@8.1", "php@8.3"].enumerated().map { index, name in
            var php = Instance(engine: .php, name: name, port: 9000 + index)
            php.formula = "vendor/tools/" + name
            return php
        }
        let workspace = Workspace(instances: services)
        let report = try await brew.dependencyReport(for: workspace)
        XCTAssertEqual(report.affected, ["vendor/tools/php@8.1"])
        XCTAssertEqual(report.installs, ["libxml2"])
        XCTAssertEqual(report.issues.count, 2)
        XCTAssertTrue(report.issues.contains { $0.contains("vendor/tools/php@7.4") })
        XCTAssertTrue(report.issues.contains { $0.contains("vendor/tools/php@8.3") })
        let commands = try await brew.confirmedDependencies(report, for: workspace)
        XCTAssertEqual(commands.map(\.arguments), [["install", "--formula", "--only-dependencies", "php@8.1"]])
        try assertReadOnlyQueries()
    }

    func testHTTPSProposesMissingMkcertAndItsDependenciesWithoutTrustingACertificate() async throws {
        var web = Instance(engine: .nginx, name: "Sites", port: 8080)
        web.sites = [Site(host: "app.test", root: root.path, php: "", https: true)]
        let workspace = Workspace(instances: [web])
        let report = try await brew.dependencyReport(for: workspace)
        XCTAssertEqual(report.installs, ["mkcert", "nss"])
        XCTAssertEqual(report.affected, ["nginx"])
        XCTAssertTrue(report.issues.isEmpty)
        let commands = try await brew.confirmedDependencies(report, for: workspace)
        XCTAssertEqual(commands.map(\.arguments), [["install", "--formula", "--skip-link", "mkcert"]])
        XCTAssertEqual(commands.map(\.executable), [binary])
        try assertReadOnlyQueries()
    }

    func testHTTPOrExistingMkcertNeedsNoCertificateInstallation() async throws {
        var web = Instance(engine: .nginx, name: "Sites", port: 8080)
        web.sites = [Site(host: "app.test", root: root.path, php: "")]
        let http = try await brew.dependencyReport(for: Workspace(instances: [web]))
        XCTAssertEqual(http, DependencyReport())
        let tool = root.appendingPathComponent("opt/mkcert/bin/mkcert")
        try fm.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 99\n".utf8).write(to: tool)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        web.sites[0].https = true
        let https = try await brew.dependencyReport(for: Workspace(instances: [web]))
        XCTAssertEqual(https, DependencyReport())
        XCTAssertFalse(try calls().contains { $0.contains("mkcert") })
    }
}
