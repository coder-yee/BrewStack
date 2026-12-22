import XCTest
@testable import BrewCore

final class PECLPlanTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("php-dependencies-\(UUID())")
    private var brew: Brew { Brew(executable: root.appendingPathComponent("bin/brew")) }

    override func setUpWithError() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let script = #"""
        #!/bin/sh
        set -eu
        root="$(dirname "$(dirname "$0")")"
        case "$*" in
          "install --formula --only-dependencies --dry-run libmemcached") : ;;
          "info --json=v2 --formula libmemcached")
            echo '{"formulae":[{"name":"libmemcached","full_name":"libmemcached","aliases":[]}]}' ;;
          "install --formula --only-dependencies --dry-run cyrus-sasl")
            echo '==> Would upgrade 2 dependencies for cyrus-sasl:'
            echo 'ca-certificates openssl@4' ;;
          "install --formula --only-dependencies --dry-run libyaml")
            if test -f "$root/upgrade"; then
              echo '==> Would upgrade 1 dependency for libyaml:'
              echo 'openssl@3'
            fi ;;
          "info --json=v2 --formula libyaml")
            echo '{"formulae":[{"name":"libyaml","full_name":"libyaml","aliases":[]}]}' ;;
          "install --formula --skip-link libyaml")
            test "$HOMEBREW_NO_AUTO_UPDATE" = 1
            dir="$root/Cellar/libyaml/0.2.5"
            mkdir -p "$dir/include" "$dir/lib"
            touch "$dir/include/yaml.h" "$dir/lib/libyaml.dylib" ;;
          *) exit 1 ;;
        esac
        """#
        try Data(script.utf8).write(to: brew.executable)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: brew.executable.path)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    @MainActor
    func testMissingLibraryDryRunConfirmedInstallationAndRecheck() async throws {
        let release = PECLRelease(package: "yaml", version: "2.2.4", stability: "stable")
        let graph = PECLDependencyGraph(steps: [.init(release: release, requirements: [])], enable: [], reused: [])
        let before = try PECLLibraries(package: "yaml", version: release.version, options: [], brew: brew)
        XCTAssertTrue(before.missing.contains("libyaml"))
        let names = try await brew.peclInstallPreview(["libyaml"]).names
        XCTAssertEqual(names, ["libyaml"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Cellar").path))
        let plan = PECLPlan(graph: graph, release: release, options: [], brewTargets: names,
                            brewInstalls: names, reusedLibraries: [])
        let command = try XCTUnwrap(plan.installCommands(using: brew).first)
        try await Runner().execute(command, log: root.appendingPathComponent("install.log"), brew: brew)
        let after = try PECLLibraries(package: "yaml", version: release.version, options: [], brew: brew)
        XCTAssertFalse(after.missing.contains("libyaml"))
        XCTAssertEqual(after.options, ["--with-yaml=" + root.appendingPathComponent("Cellar/libyaml/0.2.5").path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("opt/libyaml").path))
    }

    func testMemcachedPreviewAvoidsUnnecessaryUpgradeButStillProtectsExistingLibraries() async throws {
        let sdk = root.appendingPathComponent("MacOSX.sdk")
        let fm = FileManager.default
        for file in ["usr/include/zlib.h", "usr/lib/libz.tbd", "usr/include/sasl/sasl.h", "usr/lib/libsasl2.tbd"] {
            let url = sdk.appendingPathComponent(file)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        func targets() throws -> [String] {
            let plan = try PECLLibraries(package: "memcached", version: "3.4.0", options: [], brew: brew, sdk: sdk.path)
            return plan.missing.filter { !["autoconf", "pkgconf"].contains($0) }.sorted()
        }
        let preview = try await brew.peclInstallPreview(targets())
        XCTAssertEqual(preview.names, ["libmemcached"])
        try fm.removeItem(at: sdk.appendingPathComponent("usr/include/sasl/sasl.h"))
        do {
            _ = try await brew.peclInstallPreview(targets())
            XCTFail("Missing SASL must not bypass Homebrew upgrade protection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("ca-certificates"))
            XCTAssertTrue(error.localizedDescription.contains("openssl@4"))
        }
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("Cellar").path))
    }

    func testUpgradeProposalStopsBeforeRunningInstall() async throws {
        try Data().write(to: root.appendingPathComponent("upgrade"))
        do {
            _ = try await brew.peclInstallPreview(["libyaml"])
            XCTFail("Would replace an existing dependency")
        } catch { XCTAssertTrue(error.localizedDescription.contains("openssl@3")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Cellar").path))
    }

    func testLiveNativeDependencyPreviewDoesNotInstall() async throws {
        guard ProcessInfo.processInfo.environment["DBBREW_PECL_DEPS"] == "1", let brew = Brew.detect(),
              let php = brew.installed("php@8.5.12") else { throw XCTSkip("Optional live Homebrew check") }
        let profile = PHPProfile(root: root, prefix: php)
        let list = try await PECLCatalog(network: brew.network).releases(for: "yaml", phpVersion: "8.5.12")
        let release = try XCTUnwrap(list.first { $0.stability == "stable" })
        let before = try PECLLibraries(package: "yaml", version: release.version, options: [], brew: brew)
        let plan = try await PECLPlan.resolve(release, options: [], profile: profile, brew: brew)
        XCTAssertEqual(Set(plan.brewTargets), Set(before.missing))
        let after = try PECLLibraries(package: "yaml", version: release.version, options: [], brew: brew)
        XCTAssertEqual(before, after)
        print("PASS Read-only PECL plan", release.id, plan.brewInstalls, plan.reusedLibraries)
    }
}
