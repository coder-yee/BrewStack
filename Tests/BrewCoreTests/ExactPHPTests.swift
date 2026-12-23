import XCTest
@testable import BrewCore

final class ExactPHPTests: XCTestCase {
    private func buildTools() throws -> Brew {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        for path in ["openssl@3/3.6.4/include/openssl/ssl.h", "openssl@3/3.6.4/lib/libssl.dylib",
                     "openssl@3/3.6.4/lib/libcrypto.dylib", "pkgconf/3.0.8/bin/pkg-config"] {
            let item = root.appendingPathComponent("Cellar/" + path)
            try fm.createDirectory(at: item.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: item)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: item.path)
        }
        // There is deliberately no brew executable. Planning a verified release is local.
        return Brew(executable: root.appendingPathComponent("bin/brew"))
    }

    func testOnlyOfficialSourceLinksReachTheInstaller() throws {
        let valid = "https://www.php.net/distributions/php-7.4.33.tar.gz"
        let source = try XCTUnwrap(PHPSourceArchive(urlString: valid))
        XCTAssertEqual(source.urlString, valid)
        XCTAssertEqual(source.formula, "php@7.4.33")
        XCTAssertEqual(PHPSourceArchive(urlString: "https://php.net/distributions/php-7.4.33.tar.gz"), source)
        for invalid in ["http://www.php.net", "https://www.php.net.attacker.com", "https://user@www.php.net",
                        "https://www.php.net:443", "https://www.php.net@attacker.com", "file://www.php.net",
                        "https://www.php.net/path/.."] {
            XCTAssertNil(PHPSourceArchive(urlString: invalid + "/distributions/php-7.4.33.tar.gz"), invalid)
        }
        for suffix in ["\n", "?v=1", "#fragment", ".sig", "/..", "\";system('id')", "%00"] {
            XCTAssertNil(PHPSourceArchive(urlString: valid + suffix))
        }
        for bad in ["7.4.32", "7.04.33", "5.6.40", "8.00.1", "8.3", "8.4.0RC1", "8.3.-1"] {
            XCTAssertNil(PHPSourceArchive(urlString: valid.replacingOccurrences(of: "7.4.33", with: bad)))
        }
    }

    func testLegacyArchivesHaveDistinctDigestsAndBuildWithOpenSSL3Only() async throws {
        let brew = try buildTools()
        let base = "https://www.php.net/distributions/php-7.4.33.tar."
        let official = ["gz": "5a2337996f07c8a097e03d46263b5c98d2c8e355227756351421003bea8f463e",
                        "xz": "924846abf93bc613815c55dd3f5809377813ac62a9ec4eb3778675b82a27b927",
                        "bz2": "4e8117458fe5a475bf203128726b71bcbba61c42ad463dffadee5667a198a98a"]
        let typed = try await brew.protectedInstallationPlan("php@7.4.33")
        for (format, hash) in official {
            let plan = try await brew.protectedInstallationPlan(base + format)
            XCTAssertEqual(plan.map(\.arguments), [["install", "--formula", "--skip-link", "dbbrew/local/dbbrew-php@7.4.33"]])
            let recipe = try XCTUnwrap(plan.first?.recipe)
            if format == "gz" { XCTAssertEqual(recipe, typed.first?.recipe) }
            XCTAssertTrue(recipe.ruby.contains(base + format))
            XCTAssertTrue(recipe.ruby.contains(hash))
            XCTAssertTrue(recipe.ruby.contains("#ifdef RSA_SSLV23_PADDING"))
            XCTAssertTrue(recipe.ruby.contains("--enable-fpm"))
            XCTAssertTrue(recipe.ruby.contains("openssl@3/3.6.4"))
            XCTAssertFalse(recipe.ruby.contains("openssl@4"))
        }
        let cellar = brew.prefix.appendingPathComponent("Cellar")
        let ssl4 = cellar.appendingPathComponent("openssl@4/4.0.3")
        try FileManager.default.createDirectory(at: ssl4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: cellar.appendingPathComponent("openssl@3/3.6.4"), to: ssl4)
        XCTAssertTrue(brew.canBuildPHP("8.6.1"))
        for selection in ["php@7.4.33", base + "gz"] {
            do {
                _ = try await brew.protectedInstallationPlan(selection)
                XCTFail("Unexpected fallback to OpenSSL 4 or Brew history")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("openssl@3"))
            }
        }
    }

    func testSourceMetadataMatchesFormatAndInstalledVersionsAreReused() async throws {
        let sha = String(repeating: "b", count: 64)
        let metadata = try JSONSerialization.data(withJSONObject: ["version": "8.5.12",
           "source": [["filename": "php-8.5.12.tar.gz", "sha256": sha],
                      ["filename": "php-8.5.12.tar.xz", "sha256": String(repeating: "a", count: 64)]]])
        XCTAssertEqual(try PHPRelease.digest(metadata, version: "8.5.12", format: .gz), sha)
        XCTAssertThrowsError(try PHPRelease.digest(metadata, version: "8.5.12", format: .bz2))
        let brew = try buildTools()
        let recipe = try brew.phpReleaseRecipe("8.5.12", sha256: sha, format: .gz)
        XCTAssertTrue(recipe.ruby.contains("php-8.5.12.tar.gz"))
        XCTAssertFalse(recipe.ruby.contains("php-8.5.12.tar.xz"))
        XCTAssertFalse(recipe.ruby.contains("RSA_SSLV23_PADDING"))
        let dir = brew.prefix.appendingPathComponent("Cellar/dbbrew-php@7.4.33/7.4.33")
        let fpm = dir.appendingPathComponent("sbin/php-fpm")
        try FileManager.default.createDirectory(at: fpm.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: fpm)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fpm.path)
        try Data(#"{"source":{"tap":"dbbrew/local"}}"#.utf8).write(to: dir.appendingPathComponent("INSTALL_RECEIPT.json"))
        let plan = try await brew.protectedInstallationPlan("https://www.php.net/distributions/php-7.4.33.tar.gz")
        XCTAssertTrue(plan.isEmpty)
    }

    func testPinnedPHPIsPlannedOfflineAndNeverClonesCore() async throws {
        let brew = try buildTools()
        let commands = try await brew.protectedInstallationPlan("php@8.5.12")
        XCTAssertEqual(commands.map(\.arguments), [["install", "--formula", "--skip-link", "dbbrew/local/dbbrew-php@8.5.12"]])
        let recipe = try XCTUnwrap(commands.first?.recipe)
        XCTAssertEqual(recipe.version, "8.5.12")
        XCTAssertTrue(recipe.ruby.contains("php-8.5.12.tar.xz"))
        XCTAssertTrue(recipe.ruby.contains("08bc2eba2a588654ade1357174aa646b761556c862dda0678345ee29ed481209"))
        XCTAssertTrue(recipe.ruby.contains("2a5cfc5ae259e4e97f86b68dfffc152cdaffe94e2060b770cb827238d769fc05"))
        XCTAssertTrue(recipe.ruby.contains("mirrors.tuna.tsinghua.edu.cn/macports/distfiles/php85/"))
        XCTAssertTrue(recipe.ruby.contains("mirrors.nju.edu.cn/gentoo/distfiles/b1/"))
        XCTAssertTrue(recipe.ruby.contains("--enable-fpm"))
        XCTAssertFalse(recipe.ruby.contains("8.6."))
        var php = Instance(engine: .php, name: "PHP", port: 9000)
        php.formula = "php@8.5.12"
        let report = try await brew.dependencyReport(for: Workspace(instances: [php]))
        XCTAssertTrue(report.issues.isEmpty)
        XCTAssertFalse(report.needsInstall)
    }

    func testBundledPHPExtensionsAndUnmodifiedOldRecipes() throws {
        let brew = try buildTools()
        for (version, format) in [("7.4.33", PHPSourceArchive.Format.gz), ("8.5.12", .xz), ("8.6.1", .bz2)] {
            let recipe = try brew.phpReleaseRecipe(version, sha256: String(repeating: "a", count: 64), format: format)
            for flag in ["--enable-shmop", "--enable-sysvsem", "--enable-sysvshm", "--enable-sysvmsg",
                         "--enable-calendar", "--enable-ftp", "--enable-soap", "--with-bz2=#{sdk}/usr"] {
                XCTAssertEqual(recipe.ruby.components(separatedBy: flag).count, 2, flag)
            }
            let previous = recipe.ruby.components(separatedBy: "\n").filter {
                !$0.contains("--enable-shmop") && !$0.contains("--enable-calendar")
            }.joined(separator: "\n")
            XCTAssertTrue(recipe.matchesPreviousPHPRecipe(Data(previous.utf8)))
            XCTAssertFalse(recipe.matchesPreviousPHPRecipe(Data((previous + "# edited").utf8)))
            XCTAssertFalse(recipe.matchesPreviousPHPRecipe(Data(recipe.ruby.replacingOccurrences(
                of: "--enable-shmop", with: "--disable-shmop").utf8)))
        }
    }

    @MainActor
    func testRetryUpdatesOnlyRecognizedUninstalledPHPTemplates() async throws {
        let brew = try buildTools()
        let commands = try await brew.protectedInstallationPlan("php@8.5.12")
        let recipe = try XCTUnwrap(commands.first?.recipe)
        let tap = brew.prefix.appendingPathComponent("Library/Taps/dbbrew/homebrew-local")
        let folder = tap.appendingPathComponent("Formula")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("DB Brew Server\n".utf8).write(to: tap.appendingPathComponent(".dbbrew-managed"))
        let file = folder.appendingPathComponent(recipe.name + ".rb")
        let log = brew.prefix.appendingPathComponent("test.log")
        let old = recipe.ruby.components(separatedBy: "\n").filter {
            !$0.contains("--enable-shmop") && !$0.contains("--enable-calendar")
        }.joined(separator: "\n")
            .replacingOccurrences(of: PHPRelease.sourceURLBlock(version: recipe.version)
                .replacingOccurrences(of: "\n", with: "\n  "),
                with: #"url "https://www.php.net/distributions/php-8.5.12.tar.xz""#)
            .replacingOccurrences(of: PHPRelease.onigURLBlock.replacingOccurrences(of: "\n", with: "\n    "),
                with: #"url "https://github.com/kkos/oniguruma/releases/download/v6.9.10/onig-6.9.10.tar.gz""#)
        XCTAssertNotEqual(old, recipe.ruby)
        let runner = Runner()
        try Data(old.utf8).write(to: file)
        try await runner.prepare(recipe, log: log, brew: brew)
        XCTAssertEqual(try String(contentsOf: file), recipe.ruby)
        let edited = old + "# local edit\n"
        try Data(edited.utf8).write(to: file)
        do {
            try await runner.prepare(recipe, log: log, brew: brew)
            XCTFail("Overwrote a modified local formula")
        } catch is Problem {}
        XCTAssertEqual(try String(contentsOf: file), edited)
    }

    func testSameFormulaSurvivesSwitchingMirrorsAndReusesTheExactKeg() async throws {
        let brew = try buildTools()
        let request = "php@8.5.12"
        let commands = try await brew.protectedInstallationPlan(request)
        let recipe = try XCTUnwrap(commands.first?.recipe)
        for domain in ["mirrors.ustc.edu.cn", "mirrors.tuna.tsinghua.edu.cn", "mirror.sjtu.edu.cn",
                       "mirrors.cloud.tencent.com", "mirrors.nju.edu.cn", "mirrors.hit.edu.cn"] {
            let changed = brew.configured(network: BrewNetwork(bottles: "https://\(domain)/homebrew-bottles"))
            let plan = try await changed.protectedInstallationPlan(request)
            XCTAssertEqual(plan.first?.recipe, recipe)
        }
        let dir = brew.prefix.appendingPathComponent("Cellar/dbbrew-php@8.5.12/8.5.12")
        let binary = dir.appendingPathComponent("sbin/php-fpm")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try Data(#"{"source":{"tap":"dbbrew/local"}}"#.utf8).write(to: dir.appendingPathComponent("INSTALL_RECEIPT.json"))
        let reuse = try await brew.protectedInstallationPlan(request)
        XCTAssertTrue(reuse.isEmpty)
        XCTAssertNil(brew.installed("php@8.5.13"))
    }

    /// Inspect the actual URL and fallback directives emitted in each Ruby branch.
    private func urls(_ block: String, for host: String) -> [String] {
        var active = false
        var urls: [String] = []
        for line in block.components(separatedBy: "\n") {
            if line.hasPrefix("when ") {
                active = line.contains("\"https://\(host)/homebrew-bottles\"")
            } else if line == "else" {
                active = urls.isEmpty
            } else if active, let match = line.wholeMatch(of: #/  (url|mirror) "([^"]+)"/#) {
                XCTAssertEqual(String(match.1), urls.isEmpty ? "url" : "mirror")
                urls.append(String(match.2))
            }
        }
        return urls
    }

    func testVerifiedPHPMirrorsStartWithSelectionAndKeepTheOriginalArchive() {
        let php = PHPRelease.sourceURLBlock(version: "8.5.12")
        let hosts = ["mirror.sjtu.edu.cn", "mirrors.tuna.tsinghua.edu.cn", "mirrors.cloud.tencent.com", "mirrors.nju.edu.cn"]
        let sources = hosts.map { "https://\($0)/macports/distfiles/php85/php-8.5.12.tar.xz" }
        let official = "https://www.php.net/distributions/php-8.5.12.tar.xz"
        for (host, source) in zip(hosts, sources) {
            let urls = self.urls(php, for: host)
            XCTAssertEqual(urls, [source] + sources.filter { $0 != source } + [official])
        }
        XCTAssertEqual(urls(php, for: "unknown.invalid"), [official] + sources)
        XCTAssertEqual(urls(php, for: "mirrors.bfsu.edu.cn").first, sources[1])
        XCTAssertEqual(urls(php, for: "mirrors.ustc.edu.cn").first, sources[0])
        for invalid in ["mirrors.ustc.edu.cn/macports", "mirrors.bfsu.edu.cn/macports",
                        "mirrors.sdu.edu.cn/macports", "mirrors.huaweicloud.com/macports"] {
            XCTAssertFalse(php.contains(invalid))
        }
    }

    func testNewReleaseUsesVerifiedBackupAndOlderVersionsKeepTheirOwnPaths() {
        let latest = PHPRelease.sourceURLBlock(version: "8.6.1")
        XCTAssertTrue(latest.hasPrefix(#"url "https://www.php.net/distributions/php-8.6.1.tar.xz""#))
        XCTAssertTrue(latest.contains("https://cdn.jsdelivr.net/gh/php/web-php-distributions@7d7c7f4cedc5f03a8a1b3a09980eb2429c300233/php-8.6.1.tar.xz"))
        XCTAssertFalse(latest.contains("macports"))
        XCTAssertNotNil(PHPRelease.checksums["8.6.1"])
        let older = urls(PHPRelease.sourceURLBlock(version: "8.4.9"), for: "mirrors.nju.edu.cn")
        XCTAssertEqual(older.first, "https://mirrors.nju.edu.cn/macports/distfiles/php84/php-8.4.9.tar.xz")
        XCTAssertTrue(older.contains("https://www.php.net/distributions/php-8.4.9.tar.xz"))
        XCTAssertLessThanOrEqual(older.count, 4)
    }

    func testOnigurumaUsesItsOwnVerifiedHostsAndLimitsRetries() {
        let block = PHPRelease.onigURLBlock
        let original = "https://sources.buildroot.net/oniguruma/onig-6.9.10.tar.gz"
        for host in ["mirrors.hit.edu.cn", "mirrors.nju.edu.cn", "mirrors.tuna.tsinghua.edu.cn",
                     "mirrors.cloud.tencent.com", "mirrors.zju.edu.cn", "mirrors.sustech.edu.cn",
                     "mirrors.aliyun.com"] {
            let urls = self.urls(block, for: host)
            XCTAssertEqual(urls.first, "https://\(host)/gentoo/distfiles/b1/onig-6.9.10.tar.gz")
            XCTAssertEqual(urls.last, original)
            XCTAssertEqual(Set(urls).count, urls.count)
            XCTAssertLessThanOrEqual(urls.count, 5)
        }
        XCTAssertFalse(block.contains("mirror.sjtu.edu.cn/gentoo"))
        XCTAssertFalse(block.contains("mirrors.ustc.edu.cn/gentoo"))
        XCTAssertEqual(urls(block, for: "unknown.invalid").first, original)
    }

    func testNoEligibleBrewFormulaOrLocalToolsDoesNotTriggerHistoryClone() async throws {
        let brew = try buildTools()
        try FileManager.default.removeItem(at: brew.prefix.appendingPathComponent("Cellar/pkgconf"))
        do {
            _ = try await brew.protectedInstallationPlan("php@8.5.12")
            XCTFail("Missing tools should not result in an extract plan")
        } catch let error as Problem {
            XCTAssertTrue(error.localizedDescription.contains("pkgconf"))
        }
    }

    func testExactReleaseVerifiesFilenameVersionAndSingleDigest() throws {
        let version = "8.5.11"
        let sha = String(repeating: "b", count: 64)
        func data(_ number: String, _ file: String, _ digest: String, duplicate: Bool = false) throws -> Data {
            let archive = ["filename": file, "sha256": digest]
            return try JSONSerialization.data(withJSONObject: ["version": number, "source": duplicate ? [archive, archive] : [archive]])
        }
        let file = "php-8.5.11.tar.xz"
        XCTAssertEqual(try PHPRelease.digest(data(version, file, sha), version: version), sha)
        for invalid in try [data("8.6.0", file, sha), data(version, "php-8.5.12.tar.xz", sha),
                            data(version, file, "abc"), data(version, file, sha, duplicate: true)] {
            XCTAssertThrowsError(try PHPRelease.digest(invalid, version: version))
        }
        for invalid in ["8.05.12", "8.5.012", "8.5.12\n", "8.5.12; echo", "8.5.12.1"] {
            XCTAssertNil(Brew.Formula("php@" + invalid))
        }
        for name in ["php", "php@8.5", "mysql@8.5.12", "vendor/tools/php@8.5.12"] {
            XCTAssertNil(PHPRelease.requested(name))
        }
    }

    func testOtherSupportedPatchesAlsoCheckOnlyTheirLocalBuildRequirementsAtLaunch() async throws {
        let brew = try buildTools()
        var item = Instance(engine: .php, name: "PHP", port: 9000)
        item.formula = "php@8.5.11"
        let report = try await brew.dependencyReport(for: Workspace(instances: [item]))
        XCTAssertFalse(report.needsInstall)
        XCTAssertTrue(report.issues.isEmpty)
    }
}
