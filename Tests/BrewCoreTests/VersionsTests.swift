import XCTest
@testable import BrewCore

final class VersionsTests: XCTestCase {
    func testOlderTapIndexDoesNotOfferADuplicateDefaultForTheManagedVersion() {
        let formula = "mongodb-community@9.0.9"
        let installed = [formula: URL(fileURLWithPath: "/fixture/Cellar/dbbrew-llvm-mongodb-community@9.0.9/9.0.9")]
        var catalog = VersionCatalog()
        catalog.available = [VersionEntry(formula: "mongodb-community", version: "9.0.2")]
        let result = catalog.entries(for: .mongodb, installed: installed, selected: formula, query: "")
        XCTAssertEqual(result.map(\.formula), [formula])
        catalog.available = [VersionEntry(formula: "mongodb-community", version: "9.0.10")]
        XCTAssertEqual(catalog.entries(for: .mongodb, installed: installed, selected: formula, query: "").count, 2)
    }

    func testCandidatesFilterFamilyAndKeepDistinctTaps() {
        let output = """
        php      php@8.3    homebrew/core/php@8.3
        alternatives/tools/php@8.3    shivammathur/php/php@8.3
        phpunit php-fpm php@latest php@8..1 php@8.1.2.3 php@8;echo
        php@8.3 mysql@8.4 ../bad/php --help
        """
        XCTAssertEqual(Brew.candidates(output, for: .php),
                       ["alternatives/tools/php@8.3", "php", "php@8.3", "shivammathur/php/php@8.3"])
        XCTAssertEqual(Brew.candidates(output, for: .mysql), ["mysql@8.4"])
        XCTAssertTrue(Brew.candidates(output, for: .nginx).isEmpty)
    }

    func testMongoNormalizesOnlyTheOfficialTap() {
        let output = """
        mongodb/brew/mongodb-community mongodb-community
        mongodb/brew/mongodb-community@8.0 mongodb-community@8.0
        vendor/brew/mongodb-community@8.0 mongodb/brew/mongodb-community-shell
        mongodb/brew/mongodb-database-tools mongodb-enterprise
        """
        XCTAssertEqual(Brew.candidates(output, for: .mongodb),
                       ["mongodb-community", "mongodb-community@8.0", "vendor/brew/mongodb-community@8.0"])
    }

    func testMetadataExcludesDisabledUnstableAndUnrelatedFormulae() throws {
        let data = Data("""
        {"formulae":[
          {"full_name":"homebrew/core/php","versions":{"stable":"8.5.2"},"disabled":false},
          {"full_name":"vendor/tap/php@8.3","versions":{"stable":"8.3.20"},"deprecated":true},
          {"full_name":"php@8.1","versions":{"stable":"8.1.31"},"disabled":true},
          {"full_name":"php@8.6","versions":{"stable":null,"head":"HEAD"}},
          {"full_name":"php@8.7","versions":{"stable":""}},
          {"full_name":"nginx","versions":{"stable":"1.26.3"}}
        ],"casks":[]}
        """.utf8)
        XCTAssertEqual(try Brew.parseInfo(data, for: .php), [
            VersionEntry(formula: "php", version: "8.5.2"),
            VersionEntry(formula: "vendor/tap/php@8.3", version: "8.3.20")
        ])
        XCTAssertThrowsError(try Brew.parseInfo(Data("not JSON".utf8), for: .php))
    }

    func testCatalogSearchByFormulaTapAndPatchVersion() {
        var catalog = VersionCatalog()
        catalog.available = [
            VersionEntry(formula: "php@8.3", version: "8.3.9"),
            VersionEntry(formula: "vendor/tools/php@8.3", version: "8.3.11"),
            VersionEntry(formula: "other/tools/php@8.3", version: "8.3.11"),
            VersionEntry(formula: "mysql@8.3", version: "8.3.11")
        ]
        func names(_ query: String) -> [String] {
            catalog.entries(for: .php, installed: [:], selected: "mysql", query: query).map(\.formula)
        }
        XCTAssertEqual(names("  PHP@8.3 "), ["other/tools/php@8.3", "vendor/tools/php@8.3", "php@8.3"])
        XCTAssertEqual(names("8.3.11"), ["other/tools/php@8.3", "vendor/tools/php@8.3"])
        XCTAssertEqual(names("VENDOR"), ["vendor/tools/php@8.3"])
        XCTAssertEqual(names("8.3.9"), ["php@8.3"])
        XCTAssertTrue(names("mysql").isEmpty)
    }

    func testInstalledKegsTakePrecedenceOverCatalogVersionsAndSurviveOffline() {
        var catalog = VersionCatalog()
        catalog.available = [
            VersionEntry(formula: "php", version: "8.5.4"),
            VersionEntry(formula: "php@8.3", version: "8.3.23")
        ]
        let installed = [
            "php@8.3": URL(fileURLWithPath: "/fixture/Cellar/php@8.3/8.3.17_2"),
            "php@8.1": URL(fileURLWithPath: "/fixture/Cellar/php@8.1/8.1.32"),
            "redis": URL(fileURLWithPath: "/fixture/Cellar/redis/8.2.0")
        ]
        let entries = catalog.entries(for: .php, installed: installed, selected: "php", query: "")
        XCTAssertEqual(entries, [
            VersionEntry(formula: "php@8.3", version: "8.3.17"),
            VersionEntry(formula: "php@8.1", version: "8.1.32"),
            VersionEntry(formula: "php", version: "8.5.4")
        ])
        let offline = VersionCatalog().entries(for: .php, installed: installed,
                                               selected: "vendor/tools/php@7.4", query: "")
        XCTAssertEqual(offline.map(\.formula), ["php@8.3", "php@8.1", "vendor/tools/php@7.4"])
    }

    func testManualInputExpandsNumbersAndValidatesTheEngine() {
        XCTAssertEqual(VersionCatalog.custom("  1.26.3\n", engine: .nginx), "nginx@1.26.3")
        XCTAssertEqual(VersionCatalog.custom("17", engine: .postgresql), "postgresql@17")
        XCTAssertEqual(VersionCatalog.custom("8.0", engine: .mongodb), "mongodb-community@8.0")
        XCTAssertEqual(VersionCatalog.custom(" Vendor/Tap/PHP@8.1 ", engine: .php), "vendor/tap/php@8.1")
        XCTAssertEqual(VersionCatalog.custom("memcached", engine: .memcached), "memcached")
        for invalid in ["", " ", "mysql@8.4", "--force", "php@8..3", "8.3; echo", "../tap/php", "8.3.1.2"] {
            XCTAssertNil(VersionCatalog.custom(invalid, engine: .php), invalid)
        }
    }

    func testHistoryHidesDuplicateReleasesUnlessExplicitlySelectedOrInstalled() {
        let latest = VersionEntry(formula: "nginx", version: "1.28.0")
        let exact = VersionEntry(formula: "nginx@1.28.0", version: "1.28.0")
        let older = VersionEntry(formula: "nginx@1.26.3", version: "1.26.3")
        let tap = VersionEntry(formula: "vendor/tools/nginx@1.26.3", version: "1.26.3")
        XCTAssertTrue(exact.isHistorical)
        XCTAssertFalse(tap.isHistorical)
        var catalog = VersionCatalog()
        catalog.available = [latest]
        catalog.extra = [exact, exact, older, older]
        XCTAssertEqual(catalog.entries(for: .nginx, installed: [:], selected: "nginx", query: ""),
                       [latest, older])
        XCTAssertEqual(catalog.entries(for: .nginx, installed: [:], selected: exact.formula, query: "1.28.0"),
                       [latest, exact])
        let installed = [exact.formula: URL(fileURLWithPath: "/fixture/Cellar/nginx@1.28.0/1.28.0_1")]
        XCTAssertEqual(catalog.entries(for: .nginx, installed: installed, selected: "nginx", query: ""),
                       [exact, latest, older])
        catalog.available.append(tap)
        XCTAssertEqual(catalog.entries(for: .nginx, installed: [:], selected: "nginx", query: ""),
                       [latest, tap, older])
    }

    func testSearchAndDetailsUseTwoReadOnlyCommandsAndQualifyMongo() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("版本 查询 \(UUID())")
        let executable = root.appendingPathComponent("bin/brew")
        try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // This fixture never delegates to a real brew. Reject all other subcommands.
        let fake = #"""
        #!/bin/sh
        set -eu
        [ "$HOMEBREW_NO_AUTO_UPDATE" = 1 ]
        [ "$HOMEBREW_FORCE_API_AUTO_UPDATE" = 1 ]
        [ "$HOMEBREW_NO_ANALYTICS" = 1 ]
        printf '%s\n' "$1" >> "$0.calls"
        printf 'diagnostic on stderr\n' >&2
        case "$1" in
          search)
            [ "$#" = 3 ] && [ "$2" = "--formula" ] || exit 10
            case "$3" in /*mongodb-community*/) ;; *) exit 11 ;; esac
            printf '%s\n' mongodb/brew/mongodb-community@8.0 mongodb/brew/mongodb-community \
                          mongodb-community@8.0 mongodb-community-shell mysql
            ;;
          info)
            [ "$#" = 5 ] && [ "$2" = "--json=v2" ] && [ "$3" = "--formula" ] || exit 12
            [ "$4" = "mongodb/brew/mongodb-community" ] || exit 13
            [ "$5" = "mongodb/brew/mongodb-community@8.0" ] || exit 14
            printf '%s\n' '{"formulae":[{"full_name":"mongodb/brew/mongodb-community","versions":{"stable":"8.3.1"}},{"full_name":"mongodb/brew/mongodb-community@8.0","versions":{"stable":"8.0.6"}}]}'
            ;;
          *) exit 15 ;;
        esac
        """#
        try fake.write(to: executable, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let brew = Brew(executable: executable)
        let names = try await brew.search(.mongodb)
        XCTAssertEqual(names, [VersionEntry(formula: "mongodb-community"), VersionEntry(formula: "mongodb-community@8.0")])
        let result = try await brew.details(names + [VersionEntry(formula: "php")], for: .mongodb)
        XCTAssertEqual(result, [
            VersionEntry(formula: "mongodb-community", version: "8.3.1"),
            VersionEntry(formula: "mongodb-community@8.0", version: "8.0.6")
        ])
        let empty = try await brew.details([], for: .mongodb)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(try String(contentsOf: executable.appendingPathExtension("calls"), encoding: .utf8),
                       "search\ninfo\n")
    }
}
