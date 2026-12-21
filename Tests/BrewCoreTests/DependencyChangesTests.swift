import XCTest
@testable import BrewCore

final class DependencyChangesTests: XCTestCase {
    func testBottleMirrorCacheDoesNotHideAnUpgradeOrAnUnknownAction() throws {
        let text = """
        ==> Downloading https://mirror.invalid/mkcert/manifests/1.4.4
        Trying a mirror...
        Already downloaded: /tmp/test.bottle_manifest.json

        """
        XCTAssertEqual(try DependencyChanges.parse(text, for: "mkcert"), .init(installs: [], upgrades: []))
        let upgrade = text + "==> Would upgrade 1 dependency for mkcert:\nopenssl@4"
        XCTAssertEqual(try DependencyChanges.parse(upgrade, for: "mkcert").upgrades, ["openssl@4"])
        XCTAssertThrowsError(try DependencyChanges.parse(text + "==> Would upgrade 1 formula:", for: "mkcert"))
    }

    func testVenturaPlanSeparatesMissingDependenciesFromRequiredUpgrades() throws {
        let output = """
        ==> Would install 1 dependency for memcached:
        libevent
        ==> Would upgrade 3 dependencies for memcached:
        ca-certificates
        openssl@4
        pkgconf
        """
        XCTAssertEqual(try DependencyChanges.parse(output, for: "memcached"),
                       DependencyChanges(installs: ["libevent"], upgrades: ["ca-certificates", "openssl@4", "pkgconf"]))
    }

    func testWhitespaceOnlyMeansNoDependencyChanges() throws {
        XCTAssertEqual(try DependencyChanges.parse("\n  \t\r\n", for: "nginx"),
                       DependencyChanges(installs: [], upgrades: []))
    }

    func testOldUnnumberedPlanAndGroupedNamesForAnExactTapRelease() throws {
        let output = """
        ==> Would install dependencies for php@8.5.12:
          libxml2, pkgconf, python@3.14
        ==> Would upgrade 2 dependencies for php@8.5.12:
          openssl@4  ca-certificates
        """
        let result = try DependencyChanges.parse(output, for: "dev/versions/php@8.5.12")
        XCTAssertEqual(result.installs, ["libxml2", "pkgconf", "python@3.14"])
        XCTAssertEqual(result.upgrades, ["openssl@4", "ca-certificates"])
    }

    func testUpgradeOnlyAndFullyQualifiedNames() throws {
        let output = "==> Would upgrade 1 dependency for vendor/tools/php@8.3:\r\nvendor/tools/libsigc++\r\n"
        let changes = try DependencyChanges.parse(output, for: "vendor/tools/php@8.3")
        XCTAssertEqual(changes, DependencyChanges(installs: [], upgrades: ["vendor/tools/libsigc++"]))
    }

    func testRefusesWrongTargetsAndAnyTopLevelFormulaChanges() {
        for output in [
            "==> Would install 1 formula:\nnginx 1.28.1",
            "==> Would upgrade 1 formula:\nnginx 1.27.1 -> 1.28.1",
            "==> Would install 1 dependency for nginx:\npcre2\n==> Would install 1 formula:\nnginx",
            "==> Would install 1 dependency for nginx@1.26.3:\npcre2",
            "==> Would install 1 dependency for other/tap/nginx:\npcre2",
            "==> Would install 1 dependency for nginx:\nnginx",
            "==> Would upgrade 1 dependency for nginx:\nother/tap/nginx",
            "==> Would install dependencies for php:\npcre2"
        ] {
            XCTAssertThrowsError(try DependencyChanges.parse(output, for: "nginx"), output)
        }
    }

    func testRefusesPartialOrAmbiguousSummaries() {
        for output in [
            "Error: No available formula",
            "ca-certificates\nopenssl@4",
            "==> Would install dependencies for nginx:",
            "==> Would install 2 dependencies for nginx:\npcre2",
            "==> Would upgrade 1 dependency for nginx:\npcre2\nopenssl@4",
            "==> Would install 0 dependencies for nginx:\npcre2",
            "==> Would install 9999999999999999999999999 dependencies for nginx:\npcre2",
            "==> Would install dependencies for nginx:\npcre2\n==> Would install dependencies for nginx:\nzlib",
            "==> Would install 1 dependency for nginx:\npcre2\n==> Would upgrade 1 dependency for nginx:\npcre2",
            "==> Would install 2 dependencies for nginx:\npcre2\npcre2",
            "==> Would install 1 dependency for nginx:\npcre2\nWarning: might be stale"
        ] {
            XCTAssertThrowsError(try DependencyChanges.parse(output, for: "nginx"), output)
        }
    }

    func testRejectsMalformedDependencyNamesAndShellArguments() {
        for token in ["--HEAD", "-f", "./path", "user/tap/../pkg", "tap/pkg", "bad..name", "ftp://host",
                      "pkg;true", "$(echo pkg)", "a,,b", "openssl@", "pkg@3.1.", "pkg\u{0}", "foo,"] {
            let output = "==> Would install dependencies for nginx:\n" + token
            XCTAssertThrowsError(try DependencyChanges.parse(output, for: "nginx"), token)
        }
    }
}
