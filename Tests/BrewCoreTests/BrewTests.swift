import XCTest
@testable import BrewCore

final class BrewTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("测试 Brew \(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        root = root.resolvingSymlinksInPath()
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    @discardableResult
    private func file(_ relative: String, executable: Bool = true) throws -> URL {
        let url = root.appendingPathComponent(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        try fm.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
        return url
    }

    @discardableResult
    private func linkKeg(_ formula: String, _ release: String, _ binary: String) throws -> URL {
        let path = "Cellar/\(formula)/\(release)"
        try file(path + "/" + binary)
        let keg = root.appendingPathComponent(path, isDirectory: true)
        let link = root.appendingPathComponent("opt/\(formula)")
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: keg)
        return keg
    }

    func testExplicitExecutablePreservesPrefixEvenWhenSymlinked() throws {
        let actual = try file("Homebrew/bin/brew")
        let command = root.appendingPathComponent("bin/brew")
        try fm.createDirectory(at: command.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: command, withDestinationURL: actual)
        let brew = try XCTUnwrap(Brew.detect(environment: [:], standardPrefixes: [root.path]))
        XCTAssertEqual(brew.executable.path, command.path)
        XCTAssertEqual(brew.prefix.path, root.path)
    }

    func testNeverRequestReinstallForLocalFourComponentMySQL() async throws {
        let brew = Brew(executable: root.appendingPathComponent("bin/brew"))
        let dir = try linkKeg("dbbrew-mysql@26.10.0.1", "26.10.0.1", "bin/mysqld")
        let receipt = dir.appendingPathComponent("INSTALL_RECEIPT.json")
        try Data(#"{"source":{"tap":"dbbrew/local"}}"#.utf8).write(to: receipt)
        XCTAssertEqual(brew.installed("mysql")?.path, dir.path)
        XCTAssertEqual(brew.installed("mysql@26.10.0.1")?.path, dir.path)
        XCTAssertNil(brew.installed("mysql@26.10.0"))
        XCTAssertNil(Brew.Formula("php@8.6.1.1"))
        XCTAssertTrue(VersionEntry(formula: "mysql@26.10.0.1").isHistorical)
        let commands = try await brew.protectedInstallationPlan("mysql")
        XCTAssertTrue(commands.isEmpty)
    }

    func testBrewMutationGuardsPreserveExistingPolicyAndBrokenAliases() throws {
        let brew = Brew(executable: root.appendingPathComponent("bin/brew"))
        try file("Cellar/unlinked/1.2/bin/tool")
        try linkKeg("openssl@4", "4.0.3", "bin/openssl")
        let alias = root.appendingPathComponent("opt/oldname")
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: "../missing")
        let key = "HOMEBREW_FORBIDDEN_FORMULAE"
        let inherited = [key: "protected"]
        let safe = try brew.protectedEnvironment(brew.processEnvironment(forBrew: true, inherited: inherited))
        XCTAssertEqual(safe[key], "oldname openssl@4 protected unlinked")
        for option in ["NO_AUTO_UPDATE", "NO_INSTALL_UPGRADE", "NO_INSTALLED_DEPENDENTS_CHECK", "NO_INSTALL_CLEANUP"] {
            XCTAssertEqual(safe["HOMEBREW_" + option], "1")
        }
        let server = brew.processEnvironment(forBrew: false, inherited: inherited)
        XCTAssertEqual(server[key], "protected")
        XCTAssertNil(server["HOMEBREW_NO_INSTALL_UPGRADE"])
        XCTAssertThrowsError(try brew.ensureNewNames(["oldname"]))
        XCTAssertThrowsError(try brew.ensureNewNames(["unlinked"]))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: alias.path), "../missing")
    }

    func testNewerPHPMetadataKeepsResourcesAndRespectsExplicitPins() throws {
        let cached = Data(#"{"formulae":[{"name":"php","versions":{"stable":"8.6.0"}},{"name":"oniguruma"}]}"#.utf8)
        let current = Data(#"{"name":"php","tap":"homebrew/core","versions":{"stable":"8.6.1"}}"#.utf8)
        let selected = try Brew.selectPHP(cached: cached, current: current, wanted: XCTUnwrap(Brew.Formula("php@8.6.1")))
        XCTAssertTrue(String(decoding: selected, as: UTF8.self).contains("8.6.1"))
        XCTAssertTrue(String(decoding: selected, as: UTF8.self).contains("oniguruma"))
        let older = try Brew.selectPHP(cached: cached, current: current, wanted: XCTUnwrap(Brew.Formula("php@8.6.0")))
        XCTAssertEqual(older, cached)
    }

    func testDetectUsesCustomPrefixThenSystemThenAbsolutePathAndRejectsOldPrivateCheckout() throws {
        let old = try file(".db-brew-server/homebrew/bin/brew")
        let indirect = root.appendingPathComponent("shadow/bin/brew")
        try fm.createDirectory(at: indirect.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: indirect, withDestinationURL: old)
        let custom = try file("custom/bin/brew")
        let standard = try file("system/bin/brew")
        let other = try file("extra/bin/brew")
        let defaults = [root.appendingPathComponent("system").path]
        let oldBin = old.deletingLastPathComponent()
        let oldPaths = ".:relative/bin:\(oldBin.path):\(indirect.deletingLastPathComponent().path)"
        var env = ["HOMEBREW_PREFIX": oldBin.deletingLastPathComponent().path, "PATH": oldPaths]
        XCTAssertNil(Brew.detect(environment: env, standardPrefixes: []))
        env["PATH"] = oldPaths + ":" + other.deletingLastPathComponent().path
        XCTAssertEqual(Brew.detect(environment: env, standardPrefixes: [])?.executable, other)
        XCTAssertEqual(Brew.detect(environment: env, standardPrefixes: defaults)?.executable, standard)
        env["HOMEBREW_PREFIX"] = root.appendingPathComponent("custom").path
        XCTAssertEqual(Brew.detect(environment: env, standardPrefixes: defaults)?.executable, custom)
    }

    func testDiscoveryRejectsEscapingSymlinksAndLeavesThemUntouched() throws {
        let brew = Brew(executable: try file("bin/brew"))
        let external = try file("unrelated/bin/memcached")
        let link = root.appendingPathComponent("opt/memcached")
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: external.deletingLastPathComponent().deletingLastPathComponent())
        let tool = root.appendingPathComponent("Cellar/memcached/1.6.47/bin/memcached")
        try fm.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: tool, withDestinationURL: external)
        XCTAssertNil(brew.installed("memcached"))
        XCTAssertEqual(brew.localFormulas(), [])
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: tool.path), external.path)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), root.appendingPathComponent("unrelated").path)
    }

    func testLinkedDefaultWinsAndOlderUnlinkedPatchesRemainSelectableWithoutRelinking() throws {
        let brew = Brew(executable: try file("bin/brew"))
        let linked = try linkKeg("php", "8.5.11_2", "sbin/php-fpm")
        try file("Cellar/php/8.5.12/sbin/php-fpm")
        try file("Cellar/php/8.5.9/sbin/php-fpm")
        try file("Cellar/php/8.5.12_2/sbin/php-fpm")
        try file("Cellar/php/8.5.13/bin/php")
        try file("Cellar/php/8.6.0-rc1/sbin/php-fpm")
        let before = try fm.destinationOfSymbolicLink(atPath: root.appendingPathComponent("opt/php").path)
        XCTAssertEqual(brew.installed("php")?.path, linked.path)
        XCTAssertEqual(brew.installed("php@8.5.12")?.lastPathComponent, "8.5.12_2")
        XCTAssertEqual(brew.installed("php@8.5.9")?.lastPathComponent, "8.5.9")
        XCTAssertNil(brew.installed("php@8.5.13"))
        XCTAssertNil(brew.installed("php@8.6"))
        XCTAssertTrue(try brew.install("php@8.5.12").isEmpty)
        XCTAssertEqual(Set(brew.localFormulas()), ["php", "php@8.5.12", "php@8.5.9"])
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: root.appendingPathComponent("opt/php").path), before)
    }

    func testUnlinkedKegsMatchSeriesOnlyAndPreferHighestNumericVersion() throws {
        let brew = Brew(executable: try file("bin/brew"))
        for version in ["8.4.9", "8.4.10", "8.40.1", "5.7.42"] {
            try file("Cellar/mysql/\(version)/bin/mysqld")
        }
        try file("Cellar/postgresql@17/17.8/bin/postgres")
        try file("Cellar/postgresql@17/17.8/bin/initdb")
        try file("Cellar/postgresql@17/17.9/bin/postgres")
        XCTAssertEqual(brew.installed("mysql")?.lastPathComponent, "8.40.1")
        XCTAssertEqual(brew.installed("mysql@8.4")?.lastPathComponent, "8.4.10")
        XCTAssertEqual(brew.installed("mysql@5.7")?.lastPathComponent, "5.7.42")
        XCTAssertNil(brew.installed("mysql@8.4.1"))
        XCTAssertEqual(brew.installed("postgresql")?.lastPathComponent, "17.8")
        XCTAssertEqual(brew.installed("postgresql@17")?.lastPathComponent, "17.8")
        XCTAssertNil(brew.installed("postgresql@18"))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("opt").path))
    }

    func testStaleNginxAndMismatchedRackCannotSatisfyPins() throws {
        let brew = Brew(executable: try file("bin/brew"))
        try linkKeg("nginx", "1.19.4", "bin/nginx")
        try file("Cellar/nginx@1.24/1.26.3/bin/nginx")
        XCTAssertNil(brew.installed("nginx"))
        XCTAssertNil(brew.installed("nginx@1.19.4"))
        XCTAssertNil(brew.installed("nginx@1.24"))
        try file("Cellar/nginx/1.19.5/bin/nginx")
        XCTAssertEqual(brew.installed("nginx")?.lastPathComponent, "1.19.5")
    }

    func testUnlinkedReceiptIdentifiesThirdPartyKegAndRejectsMalformedProvenance() throws {
        let brew = Brew(executable: try file("bin/brew"))
        try file("Cellar/php@8.1/8.1.34/sbin/php-fpm")
        let receipt = root.appendingPathComponent("Cellar/php@8.1/8.1.34/INSTALL_RECEIPT.json")
        try Data(#"{"source":{"tap":"vendor/php"}}"#.utf8).write(to: receipt)
        XCTAssertEqual(brew.localFormulas(), ["vendor/php/php@8.1"])
        XCTAssertNotNil(brew.installed("vendor/php/php@8.1"))
        XCTAssertNil(brew.installed("other/php/php@8.1"))
        XCTAssertNil(brew.installed("php@8.1.34"))
        try Data("unreadable".utf8).write(to: receipt)
        XCTAssertNil(brew.installed("vendor/php/php@8.1"))
    }

    func testLocalMemcachedAliasRequiresAnExactKegAndTheAppTap() throws {
        let brew = Brew(executable: try file("bin/brew"))
        let keg = "Cellar/dbbrew-memcached@1.6.48/1.6.48_2"
        let receipt = root.appendingPathComponent(keg + "/INSTALL_RECEIPT.json")
        try file(keg + "/bin/memcached")
        XCTAssertNil(brew.installed("memcached"))
        try Data(#"{"source":{"tap":"vendor/local"}}"#.utf8).write(to: receipt)
        XCTAssertNil(brew.installed("memcached@1.6.48"))
        let trusted = Data(#"{"source":{"tap":"dbbrew/local"}}"#.utf8)
        try trusted.write(to: receipt)
        let bad = "Cellar/dbbrew-memcached@1.6.49/1.6.50"
        try file(bad + "/bin/memcached")
        try trusted.write(to: root.appendingPathComponent(bad + "/INSTALL_RECEIPT.json"))
        XCTAssertEqual(brew.installed("memcached")?.lastPathComponent, "1.6.48_2")
        XCTAssertEqual(brew.installed("memcached@1.6.48")?.lastPathComponent, "1.6.48_2")
        XCTAssertNil(brew.installed("memcached@1.6.49"))
        XCTAssertNil(brew.installed("memcached@1.6.50"))
        XCTAssertEqual(brew.localFormulas(), ["memcached@1.6.48"])
        let normal = try linkKeg("memcached", "1.6.44", "bin/memcached")
        XCTAssertEqual(brew.installed("memcached")?.path, normal.path)
        XCTAssertTrue(try brew.install("memcached@1.6.48").isEmpty)
    }

    func testCoreMkcertReceiptAndInternalExecutableSymlink() throws {
        let brew = Brew(executable: try file("bin/brew"))
        let tool = try file("Cellar/mkcert/1.4.4/libexec/mkcert")
        let keg = tool.deletingLastPathComponent().deletingLastPathComponent()
        try fm.createDirectory(at: keg.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: keg.appendingPathComponent("bin/mkcert"), withDestinationURL: tool)
        try Data(#"{"source":{"tap":"homebrew/core"}}"#.utf8)
            .write(to: keg.appendingPathComponent("INSTALL_RECEIPT.json"))
        XCTAssertEqual(brew.installed("mkcert")?.path, keg.path)
    }

    func testInstallationRequiresCompleteExecutableSetAndResolvesKeg() throws {
        let brew = Brew(executable: try file("bin/brew"))
        let keg = root.appendingPathComponent("Cellar/postgresql@17/17.3", isDirectory: true)
        try fm.createDirectory(at: root.appendingPathComponent("opt"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root.appendingPathComponent("opt/postgresql@17"), withDestinationURL: keg)
        XCTAssertNil(brew.installed("postgresql@17"))
        try file("Cellar/postgresql@17/17.3/bin/postgres")
        XCTAssertNil(brew.installed("postgresql@17"))
        try file("Cellar/postgresql@17/17.3/bin/initdb", executable: false)
        XCTAssertNil(brew.installed("postgresql@17"))
        try file("Cellar/postgresql@17/17.3/bin/initdb")
        XCTAssertEqual(brew.installed("postgresql@17")?.path, keg.path)
        XCTAssertTrue(try brew.install("postgresql@17").isEmpty)
    }

    func testMariaDBLegacyNamesAndPHPFPM() throws {
        let brew = Brew(executable: try file("bin/brew"))
        try file("opt/mariadb/bin/mysqld")
        XCTAssertNil(brew.installed("mariadb"))
        try file("opt/mariadb/bin/mysql_install_db")
        XCTAssertNotNil(brew.installed("mariadb"))
        try file("opt/php@8.3/bin/php")
        XCTAssertNil(brew.installed("php@8.3"))
        try file("opt/php@8.3/sbin/php-fpm")
        XCTAssertNotNil(brew.installed("php@8.3"))
        XCTAssertNil(brew.installed("php"))
    }

    func testPlansOnlyRecognizedFormulasAndOfficialMongoTap() throws {
        let brew = Brew(executable: try file("bin/brew"))
        for formula in Brew.formulas {
            let commands = try brew.install(formula)
            XCTAssertTrue(commands.allSatisfy { $0.executable == brew.executable })
            let expected = formula == "mongodb-community"
                ? [["tap", "mongodb/brew"], ["install", "--formula", "mongodb/brew/mongodb-community"]]
                : [["install", "--formula", formula]]
            XCTAssertEqual(commands.map(\.arguments), expected)
        }
        for invalid in ["", "php@8..1", "--help", "../nginx", "custom/tap/foo", "nginx; echo x",
                        "owner//php", "a/../mysql", "-o/r/nginx", "/owner/r/php", "bad$tap/repo/php",
                        "nginx@1.26.3\n", "mysql@8@9", "php@8.1.0.0", "mkcert@1", "me/tap/mkcert"] {
            XCTAssertNil(Brew.family(invalid))
            XCTAssertNil(brew.installed(invalid))
            XCTAssertThrowsError(try brew.install(invalid))
        }
    }

    func testFamiliesTapAndVersionedPlans() throws {
        let brew = Brew(executable: try file("bin/brew"))
        for formula in ["mysql", "mysql@8.4", "mariadb@11.4", "redis@7.2", "postgresql@16",
                        "memcached", "memcached@1.6", "owner/repo/memcached@1.6",
                        "php@8.3", "nginx@1.28", "owner/repo/nginx@1.28", "shivammathur/php/php@8.1",
                        "some-owner/homebrew-tools/nginx@1.26.3"] {
            let base = formula.split(separator: "/").last!.split(separator: "@").first!
            XCTAssertEqual(Brew.family(formula), String(base))
            XCTAssertEqual(try brew.install(formula).map(\.arguments), [["install", "--formula", formula]])
        }
        for formula in ["nginx@1.26.3", "php@8.1.21", "mysql@8.4.2", "memcached@1.6.32"] {
            XCTAssertEqual(try brew.install(formula).map(\.arguments), [["install", "--formula", "--skip-link", "dbbrew/versions/" + formula]])
        }
        XCTAssertEqual(Brew.family("mongodb-community@7.0"), "mongodb-community")
        XCTAssertEqual(try brew.install("mongodb-community@7.0").map(\.arguments), [
            ["tap", "mongodb/brew"], ["install", "--formula", "mongodb/brew/mongodb-community@7.0"]
        ])
    }

    func testExactVersionRequiresMatchingKegIncludingRevision() throws {
        let brew = Brew(executable: try file("bin/brew"))
        for release in ["1.26.3_2", "1.26.3", "1.26.30", "1.26.3_rc1"] {
            let link = root.appendingPathComponent("opt/nginx")
            let path = "Cellar/nginx/\(release)"
            try file(path + "/bin/nginx")
            try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent(path))
            XCTAssertEqual(brew.installed("nginx@1.26.3") != nil, ["1.26.3_2", "1.26.3"].contains(release))
            XCTAssertEqual(brew.installed("nginx@1.26") != nil, release != "1.26.3_rc1")
            XCTAssertNil(brew.installed("owner/repo/nginx@1.26.3"))
            try fm.removeItem(at: link)
            try fm.removeItem(at: root.appendingPathComponent(path))
        }
    }

    func testLocalFormulasFilterIncompleteAndUnrelatedTools() throws {
        let brew = Brew(executable: try file("bin/brew"))
        try file("opt/php@8.1/sbin/php-fpm")
        try file("opt/redis@7.2/bin/redis-server")
        try linkKeg("nginx@1.26.3", "1.26.3", "bin/nginx")
        try file("opt/postgresql@16/bin/postgres")
        try file("opt/custom/bin/nginx")
        XCTAssertEqual(brew.localFormulas(), ["nginx@1.26.3", "php@8.1", "redis@7.2"])
        XCTAssertNil(brew.installed("shivammathur/php/php@8.1"))
        XCTAssertFalse(try brew.install("owner/repo/redis@7.2").isEmpty)
    }

    func testMemcachedDiscoveryRequiresExecutableServer() throws {
        let brew = Brew(executable: try file("bin/brew"))
        XCTAssertTrue(Brew.formulas.contains("memcached"))
        try file("opt/memcached/bin/memcached", executable: false)
        XCTAssertNil(brew.installed("memcached"))
        try file("opt/memcached/bin/memcached")
        try linkKeg("memcached@1.6.32", "1.6.32", "bin/memcached")
        XCTAssertEqual(brew.localFormulas(), ["memcached", "memcached@1.6.32"])
        XCTAssertTrue(try brew.install("memcached@1.6.32").isEmpty)
    }

    func testQualifiedFormulaDoesNotSilentlyUseAnotherTap() throws {
        let brew = Brew(executable: try file("bin/brew"))
        try file("opt/php@8.3/sbin/php-fpm")
        let receipt = root.appendingPathComponent("opt/php@8.3/INSTALL_RECEIPT.json")
        try Data(#"{"source":{"tap":"homebrew/core"}}"#.utf8).write(to: receipt)
        XCTAssertNotNil(brew.installed("php@8.3"))
        XCTAssertNotNil(brew.installed("homebrew/core/php@8.3"))
        XCTAssertNil(brew.installed("shivammathur/php/php@8.3"))
    }

    func testExactVersionChecksActualReleaseAcrossFormulaNames() throws {
        let brew = Brew(executable: try file("bin/brew"))
        try linkKeg("php@8.5.12", "8.5.13", "sbin/php-fpm")
        XCTAssertNil(brew.installed("php@8.5.12"))
        XCTAssertNil(brew.installed("vendor/php/php@8.5.12"))
        let branch = try linkKeg("php@8.5", "8.5.12_3", "sbin/php-fpm")
        XCTAssertEqual(brew.installed("php@8.5.12")?.path, branch.path)
        XCTAssertNil(brew.installed("php@8.5.1"))
        let major = try linkKeg("redis@7", "7.2.9", "bin/redis-server")
        XCTAssertEqual(brew.installed("redis@7.2.9")?.path, major.path)
    }

    private func metadataBrew() throws -> Brew {
        let executable = try file("bin/brew")
        let fake = #"""
        #!/bin/sh
        set -eu
        case "$1" in
          search) printf '%s\n' php php@8.5 php@8.4 php@8.3 vendor/tools/php@8.2 ;;
          info)
            printf '%s\n' '{"formulae":[
                {"full_name":"php","tap":"homebrew/core","versions":{"stable":"8.6.0"},"disabled":false},
                {"full_name":"homebrew/core/php@8.5","tap":"homebrew/core","versions":{"stable":"8.5.12"},"disabled":false},
                {"full_name":"php@8.4","tap":"homebrew/core","versions":{"stable":"8.4.9"},"disabled":true},
                {"full_name":"php@8.3","tap":"vendor/tools","versions":{"stable":"8.3.9"},"disabled":false},
                {"full_name":"vendor/tools/php@8.2","tap":"vendor/tools","versions":{"stable":"8.2.32"},"disabled":false}
             ],"casks":[]}'
            ;;
          *) exit 10 ;;
        esac
        """#
        try Data(fake.utf8).write(to: executable)
        return Brew(executable: executable)
    }

    func testExactPatchChoosesMatchingCoreOrVersionedBranch() async throws {
        let brew = try metadataBrew()
        let current = try await brew.installationPlan("php@8.6.0")
        XCTAssertEqual(current.map(\.arguments), [["install", "--formula", "php"]])
        let branch = try await brew.installationPlan("php@8.5.12")
        XCTAssertEqual(branch.map(\.arguments), [["install", "--formula", "php@8.5"]])
    }

    func testMatchingPatchFromVendorBranchDoesNotStandInForCore() async throws {
        let brew = try metadataBrew()
        let branch = try linkKeg("php@8.5", "8.5.12_1", "sbin/php-fpm")
        let receipt = branch.appendingPathComponent("INSTALL_RECEIPT.json")
        try Data(#"{"source":{"tap":"vendor/tools"}}"#.utf8).write(to: receipt)
        XCTAssertNotNil(brew.installed("vendor/tools/php@8.5"))
        XCTAssertNil(brew.installed("php@8.5.12"))
        let plan = try await brew.installationPlan("php@8.5.12")
        XCTAssertEqual(plan.map(\.arguments), [["install", "--formula", "--skip-link", "dbbrew/versions/php@8.5.12"]])
    }

    func testExactPatchCannotUpgradeExistingBranchOrChooseDisabledOrThirdParty() async throws {
        let brew = try metadataBrew()
        try linkKeg("php@8.5", "8.5.11", "sbin/php-fpm")
        for name in ["php@8.5.12", "php@8.5.1", "php@8.4.9", "php@8.3.9", "php@8.2.32"] {
            let plan = try await brew.installationPlan(name)
            XCTAssertEqual(plan.map(\.arguments), [["install", "--formula", "--skip-link", "dbbrew/versions/" + name]])
        }
        let existing = try await brew.installationPlan("php@8.5.11")
        XCTAssertTrue(existing.isEmpty)
    }

    func testMetadataFailurePreservesRequestedPatchAndOtherPlans() async throws {
        let executable = try file("bin/brew")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: executable)
        let brew = Brew(executable: executable)
        let fallback = try await brew.installationPlan("nginx@1.26.3")
        XCTAssertEqual(fallback.map(\.arguments), [["install", "--formula", "--skip-link", "dbbrew/versions/nginx@1.26.3"]])
        let explicit = try await brew.installationPlan("vendor/php/php@8.5.12")
        XCTAssertEqual(explicit.map(\.arguments), [["install", "--formula", "vendor/php/php@8.5.12"]])
        let ordinary = try await brew.installationPlan("mysql@8.4")
        XCTAssertEqual(ordinary.map(\.arguments), [["install", "--formula", "mysql@8.4"]])
    }
}
