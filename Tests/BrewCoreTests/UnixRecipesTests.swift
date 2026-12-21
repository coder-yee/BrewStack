import XCTest
@testable import BrewCore

final class UnixRecipesTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var brew: Brew { Brew(executable: root.appendingPathComponent("bin/brew")) }
    private let sslFiles = ["include/openssl/ssl.h", "lib/libssl.dylib", "lib/libcrypto.dylib"]
    private let archives = [
        "nginx": ("1.31.11", "https://nginx.org/download/nginx-1.31.11.tar.gz"),
        "pcre2": ("10.49", "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.49/pcre2-10.49.tar.bz2"),
        "php": ("8.6.0", "https://www.php.net/distributions/php-8.6.0.tar.xz"),
        "oniguruma": ("6.9.10", "https://github.com/kkos/oniguruma/releases/download/v6.9.10/onig-6.9.10.tar.gz"),
        "redis": ("8.12.2", "https://download.redis.io/releases/redis-8.12.2.tar.gz"),
        "postgresql@19": ("19.0", "https://ftp.postgresql.org/pub/source/v19.0/postgresql-19.0.tar.bz2")
    ]

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    private func keg(_ path: String, files: [String]) throws {
        for file in files {
            let url = root.appendingPathComponent("Cellar/\(path)/\(file)")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            if file.hasPrefix("bin/") {
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }
    }

    private func info(_ names: [String], change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
        let entries = try names.map { name -> [String: Any] in
            let (version, url) = try XCTUnwrap(archives[name])
            var entry: [String: Any] = [
                "name": name, "full_name": name, "tap": "homebrew/core", "disabled": false,
                "versions": ["stable": version], "urls": ["stable": ["url": url, "checksum": String(repeating: "a", count: 64)]],
                "bottle": ["stable": ["manifest_sha256": String(repeating: "b", count: 64)]]
            ]
            change(&entry)
            return entry
        }
        return try JSONSerialization.data(withJSONObject: ["formulae": entries])
    }

    func testNginxUsesVerifiedStaticPCRE2AndExistingOpenSSLWithoutChangingLinks() throws {
        try keg("openssl@3/3.6.4", files: sslFiles)
        try keg("openssl@4/4.0.3", files: sslFiles)
        let recipe = try XCTUnwrap(brew.unixRecipe(for: "nginx", info: info(["nginx", "pcre2"])))
        XCTAssertEqual(recipe.name, "dbbrew-nginx@1.31.11")
        XCTAssertEqual(recipe.version, "1.31.11")
        for value in ["class DbbrewNginxAT13111 < Formula", "openssl@3/3.6.4", "keg_only",
                      "--with-http_ssl_module", "--with-pcre=", "pcre2-10.49.tar.bz2", "bin.install \"objs/nginx\""] {
            XCTAssertTrue(recipe.ruby.contains(value), value)
        }
        for value in ["openssl@4", "depends_on", "manifest_sha256", "brew link", "--ignore-dependencies"] {
            XCTAssertFalse(recipe.ruby.contains(value), value)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("opt").path))
    }

    func testPHPBuildsFPMWithLocalPkgconfAndStaticRegexSupportWhenProvided() throws {
        try keg("openssl@4/4.0.3", files: sslFiles)
        let data = try info(["php", "oniguruma"])
        XCTAssertNil(try brew.unixRecipe(for: "php", info: data))
        try keg("pkgconf/3.0.8", files: ["bin/pkg-config"])
        let recipe = try XCTUnwrap(brew.unixRecipe(for: "php", info: data))
        XCTAssertEqual(recipe.name, "dbbrew-php@8.6.0")
        XCTAssertTrue(recipe.ruby.contains("https://mirror.sjtu.edu.cn/macports/distfiles/php86/php-8.6.0.tar.xz"))
        XCTAssertTrue(recipe.ruby.contains("https://mirrors.sustech.edu.cn/gentoo/distfiles/b1/onig-6.9.10.tar.gz"))
        for value in ["class DbbrewPhpAT860 < Formula", "openssl@4/4.0.3", "pkgconf/3.0.8/bin/pkg-config",
                      "--enable-fpm", "--enable-cli", "--enable-mbstring", "--enable-mbregex", "--with-pdo-mysql",
                      "--with-sqlite3", "--with-openssl", "--with-curl", "onig-6.9.10.tar.gz", "--disable-shared"] {
            XCTAssertTrue(recipe.ruby.contains(value), value)
        }
        let minimal = try XCTUnwrap(brew.unixRecipe(for: "php", info: info(["php"])))
        XCTAssertTrue(minimal.ruby.contains("--disable-mbregex"))
        XCTAssertFalse(minimal.ruby.contains("resource("))
    }

    func testPHPMirrorsNeverReplaceAnotherOnigurumaReleaseWithThePinnedResource() throws {
        try keg("openssl@3/3.6.4", files: sslFiles)
        try keg("pkgconf/3.0.8", files: ["bin/pkg-config"])
        let source = "https://github.com/kkos/oniguruma/releases/download/v6.9.11/onig-6.9.11.tar.gz"
        let data = try info(["php", "oniguruma"]) { item in
            guard item["name"] as? String == "oniguruma" else { return }
            item["versions"] = ["stable": "6.9.11"]
            item["urls"] = ["stable": ["url": source, "checksum": String(repeating: "b", count: 64)]]
        }
        let recipe = try XCTUnwrap(brew.unixRecipe(for: "php", info: data))
        XCTAssertTrue(recipe.ruby.contains(source))
        XCTAssertFalse(recipe.ruby.contains("onig-6.9.10"))
        XCTAssertFalse(recipe.ruby.contains("gentoo/distfiles/b1/"))
    }

    func testRedisOnlyBuildsServerAndCLIWithTheInstalledLibraries() throws {
        try keg("openssl@3/3.6.4", files: sslFiles)
        try keg("zstd/1.5.7_1", files: ["include/zstd.h", "lib/libzstd.dylib"])
        let recipe = try XCTUnwrap(brew.unixRecipe(for: "redis", info: info(["redis"])))
        XCTAssertEqual(recipe.name, "dbbrew-redis@8.12.2")
        for value in ["DbbrewRedisAT8122", "src/redis-server", "src/redis-cli", "BUILD_TLS=yes",
                      "zstd/1.5.7_1", "BUILD_WITH_MODULES=no", "keg_only"] {
            XCTAssertTrue(recipe.ruby.contains(value), value)
        }
    }

    func testPostgresAliasHasOneVersionAndUsesCommandLineTools() throws {
        try keg("openssl@4/4.0.3", files: sslFiles)
        let data = try info(["postgresql@19"])
        let recipe = try XCTUnwrap(brew.unixRecipe(for: "postgresql", info: data))
        XCTAssertEqual(try brew.unixRecipe(for: "postgresql@19", info: data), recipe)
        XCTAssertEqual(recipe.package, "postgresql")
        XCTAssertEqual(recipe.name, "dbbrew-postgresql@19.0")
        for value in ["DbbrewPostgresqlAT190", "/usr/bin/flex", "/usr/bin/bison", "--without-icu", "--with-ssl=openssl"] {
            XCTAssertTrue(recipe.ruby.contains(value), value)
        }
    }

    func testRejectsWrongOriginDisabledSourcesAmbiguityAndUntrustedResource() throws {
        try keg("openssl@3/3.6.4", files: sslFiles)
        XCTAssertThrowsError(try brew.unixRecipe(for: "redis", info: Data()))
        XCTAssertThrowsError(try brew.unixRecipe(for: "redis", info: info(["redis", "redis"])))
        XCTAssertThrowsError(try brew.unixRecipe(for: "nginx", info: info(["nginx"])))
        let changes: [String: Any] = [
            "full_name": "third/party/pcre2", "tap": "third/party", "disabled": true,
            "versions": ["stable": "10.49\";exit"],
            "urls": ["stable": ["url": "https://example.com/pcre2-10.49.tar.bz2", "checksum": String(repeating: "a", count: 64)]]
        ]
        for (key, value) in changes {
            let data = try info(["nginx", "pcre2"]) { if $0["name"] as? String == "pcre2" { $0[key] = value } }
            XCTAssertThrowsError(try brew.unixRecipe(for: "nginx", info: data))
        }
        let url = try XCTUnwrap(archives["redis"]).1
        let badDigest = try info(["redis"]) { $0["urls"] = ["stable": ["url": url, "checksum": "xyz"]] }
        XCTAssertThrowsError(try brew.unixRecipe(for: "redis", info: badDigest))
    }

    func testUnavailableOrUnsupportedServicesDoNotGenerateAnInstall() throws {
        let data = try info(["redis"])
        XCTAssertNil(try brew.unixRecipe(for: "redis", info: data))
        XCTAssertNil(try brew.unixRecipe(for: "redis@7", info: data))
        XCTAssertNil(try brew.unixRecipe(for: "third/party/redis", info: data))
        XCTAssertNil(try brew.unixRecipe(for: "mysql", info: data))
    }
}

