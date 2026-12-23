import Foundation
import XCTest
@testable import BrewCore

final class PECLLibrariesTests: XCTestCase {
    private var root: URL!
    private var brew: Brew!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        brew = Brew(executable: root.appendingPathComponent("bin/brew"))
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    @discardableResult
    private func install(_ name: String, _ files: [String], version: String = "1.2.3") throws -> URL {
        let keg = root.appendingPathComponent("Cellar/\(name)/\(version)")
        for relative in files {
            let file = keg.appendingPathComponent(relative)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("test".utf8).write(to: file)
            if relative.hasPrefix("bin/") {
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            }
        }
        return keg
    }

    private func tools() throws {
        try install("autoconf", ["bin/autoconf", "bin/autoheader", "bin/autom4te", "share/autoconf/autom4te.cfg"])
        try install("pkgconf", ["bin/pkg-config"])
    }

    private func check(_ name: String, _ options: [String] = []) throws -> PECLLibraries {
        try PECLLibraries(package: name, version: "6.3.0", options: options, brew: brew, sdk: nil)
    }

    func testBuildToolsAreResolvedWithoutGlobalLinks() throws {
        XCTAssertEqual(try check("apcu").missing, ["autoconf", "pkgconf"])
        try tools()
        let plan = try check("apcu")
        XCTAssertEqual(plan.missing, [])
        XCTAssertEqual(plan.prefixes.count, 2)
        let env = try PECLBuild.dependencyEnvironment(plan.prefixes + plan.prefixes, brew: brew)
        XCTAssertEqual(env["PATH"], plan.prefixes.map { $0.path + "/bin" }.joined(separator: ":"))
        XCTAssertThrowsError(try PECLBuild.dependencyEnvironment([root], brew: brew))
    }

    func testNoOptionalDependenciesForBundledOrDisabledFeatures() throws {
        try tools()
        for name in ["grpc", "mongodb", "zstd", "redis", "brotli", "openswoole", "unknown-package"] {
            XCTAssertEqual(try check(name).missing, [], name)
        }
        XCTAssertEqual(try check("swoole").missing, [])
        XCTAssertEqual(try check("swoole", ["--disable-brotli"]).missing, [])
        XCTAssertEqual(try check("redis", ["--with-liblz4"]).missing, [])
        XCTAssertEqual(try check("redis", ["--enable-redis-lz4", "--enable-redis-zstd"]).missing, ["zstd", "lz4"])
        XCTAssertEqual(try check("redis", ["--enable-redis-lz4", "--disable-redis-lz4"]).missing, [])
        XCTAssertEqual(try check("mongodb", ["--with-mongodb-sasl=cyrus"]).missing, ["cyrus-sasl"])
        XCTAssertEqual(try check("memcached", ["--disable-memcached-sasl"]).missing, ["libmemcached", "zlib"])
        XCTAssertEqual(try check("event", ["--without-event-openssl"]).missing, ["libevent"])
    }

    func testMemcachedReusesActiveMacOSSDK() throws {
        try tools()
        let sdk = URL(fileURLWithPath: try PECLBuild.toolchain().sdk)
        let usr = sdk.appendingPathComponent("usr")
        for file in ["include/zlib.h", "lib/libz.tbd", "include/sasl/sasl.h", "lib/libsasl2.tbd"] {
            guard fm.isReadableFile(atPath: usr.appendingPathComponent(file).path) else {
                throw XCTSkip("Active SDK does not provide " + file)
            }
        }
        let plan = try PECLLibraries(package: "memcached", version: "3.4.0", options: [], brew: brew)
        XCTAssertEqual(plan.missing, ["libmemcached"])
        XCTAssertEqual(plan.options, ["--with-zlib-dir=" + usr.path])
        XCTAssertEqual(plan.prefixes.count, 2)
        XCTAssertNoThrow(try PECLBuild.dependencyEnvironment(plan.prefixes, brew: brew))
    }

    func testMemcachedChecksSDKFilesIndependentlyAndHonorsExplicitPrefixes() throws {
        try tools()
        let sdk = try install("fixture", ["usr/include/zlib.h", "usr/lib/libz.tbd", "usr/include/sasl/sasl.h"])
        func plan(_ flags: [String] = []) throws -> PECLLibraries {
            try PECLLibraries(package: "memcached", version: "3.4.0", options: flags, brew: brew, sdk: sdk.path)
        }
        XCTAssertEqual(try plan().missing, ["libmemcached", "cyrus-sasl"])
        XCTAssertEqual(try plan(["--disable-memcached-sasl"]).missing, ["libmemcached"])
        let outside = root.appendingPathComponent("escape.tbd")
        try Data().write(to: outside)
        let sasl = sdk.appendingPathComponent("usr/lib/libsasl2.tbd")
        try fm.createSymbolicLink(at: sasl, withDestinationURL: outside)
        XCTAssertTrue(try plan().missing.contains("cyrus-sasl"))
        try fm.removeItem(at: sasl)
        try Data().write(to: sasl)
        XCTAssertEqual(try plan().missing, ["libmemcached"])
        XCTAssertThrowsError(try plan(["--with-zlib-dir=" + root.path]))
        let custom = try install("private-zlib", ["include/zlib.h", "lib/libz.dylib"])
        XCTAssertTrue(try plan(["--with-zlib-dir=" + custom.path]).options.isEmpty)
        let keg = try install("zlib", ["include/zlib.h", "lib/libz.dylib"])
        XCTAssertEqual(try plan().options, ["--with-zlib-dir=" + keg.path])
        try fm.removeItem(at: keg)
        try fm.removeItem(at: sdk.appendingPathComponent("usr/include/zlib.h"))
        XCTAssertEqual(try plan().missing, ["libmemcached", "zlib"])
    }

    func testOtherExtensionsResolveOnlySupportedSDKLibraries() throws {
        try tools()
        let sdk = try install("fixture", ["usr/include/zlib.h", "usr/lib/libz.tbd", "usr/include/sasl/sasl.h",
                                           "usr/lib/libsasl2.tbd", "usr/include/tidy/tidy.h", "usr/lib/libtidy.tbd",
                                           "usr/include/curl/curl.h", "usr/lib/libcurl.tbd", "usr/include/sqlite3.h",
                                           "usr/lib/libsqlite3.tbd", "usr/include/uuid/uuid.h"])
        func plan(_ package: String, _ flags: [String] = []) throws -> PECLLibraries {
            try PECLLibraries(package: package, version: "6.3.1", options: flags, brew: brew, sdk: sdk.path)
        }
        for (package, flag) in [("memcache", "with-zlib-dir"), ("pecl_http", "with-http-zlib-dir"),
                                ("tidy", "with-tidy")] {
            let result = try plan(package)
            XCTAssertTrue(result.missing.isEmpty, package)
            XCTAssertEqual(result.options, ["--" + flag + "=" + sdk.path + "/usr"], package)
            XCTAssertEqual(result.prefixes.count, 2)
            XCTAssertThrowsError(try plan(package, ["--" + flag + "=" + root.path]))
        }
        let mongo = try plan("mongodb", ["--with-mongodb-zlib=system", "--with-mongodb-sasl=cyrus"])
        XCTAssertEqual(mongo.missing, [])
        XCTAssertTrue(mongo.options.isEmpty)
        XCTAssertTrue(try plan("mongodb", ["--with-mongodb-sasl"]).missing.isEmpty)
        XCTAssertEqual(try plan("openswoole", ["--enable-hook-curl"]).missing, [])
        XCTAssertEqual(try plan("uuid").missing, ["util-linux"])
        XCTAssertEqual(try plan("zip").missing, ["libzip"])
        XCTAssertEqual(try plan("mongodb", ["--with-mongodb-ssl=openssl"]).missing, ["openssl@3"])
        try fm.removeItem(at: sdk.appendingPathComponent("usr/lib/libz.tbd"))
        XCTAssertEqual(try plan("memcache").missing, ["zlib"])
        XCTAssertEqual(try plan("pecl_http").missing, ["zlib"])
        XCTAssertEqual(try plan("mongodb", ["--with-mongodb-zlib=system", "--with-mongodb-sasl=cyrus"]).missing, ["zlib"])
        XCTAssertTrue(try plan("mongodb", ["--with-mongodb-zlib=bundled", "--without-mongodb-sasl"]).missing.isEmpty)
    }

    func testMongoDBSystemDriverSkipsBundledDriverDependencies() throws {
        try tools()
        let flags = ["--with-mongodb-system-libs", "--with-mongodb-sasl=cyrus", "--with-mongodb-ssl=openssl",
                     "--with-mongodb-zlib=system", "--with-mongodb-snappy", "--with-mongodb-zstd"]
        XCTAssertEqual(try check("mongodb", flags).missing, ["mongo-c-driver"])
        XCTAssertEqual(try check("mongodb", ["--with-mongodb-sasl"]).missing, ["cyrus-sasl"])
        XCTAssertTrue(try check("pecl_http", ["--without-http-zlib-dir"]).missing.isEmpty)
    }

    func testSDKPrefixesSurviveBareFlagsAndRespectExplicitOverrides() throws {
        try tools()
        let sdk = try install("sdk", ["usr/include/zlib.h", "usr/lib/libz.tbd"])
        let phpConfig = root.appendingPathComponent("bin/php-config")
        for flag in ["--with-zlib-dir", "--with-zlib-dir=yes"] {
            let flags = ["--without-zlib-dir", flag]
            let plan = try PECLLibraries(package: "memcache", version: "8.2", options: flags, brew: brew, sdk: sdk.path)
            let args = try PECLBuild.arguments(defaults: [], options: plan.buildOptions(flags), phpConfig: phpConfig)
            XCTAssertEqual(Array(args.dropFirst()), ["--with-zlib-dir=" + sdk.path + "/usr"])
        }
        let keg = try install("custom-zlib", ["include/zlib.h", "lib/libz.dylib"])
        let flags = ["--with-zlib-dir=" + keg.path]
        let custom = try PECLLibraries(package: "memcache", version: "8.2", options: flags, brew: brew, sdk: sdk.path)
        XCTAssertEqual(custom.buildOptions(flags), flags)
    }

    func testSwooleOptionalBrotliAndPECLDefaults() throws {
        try tools()
        let config = root.appendingPathComponent("php-config")
        func arguments(_ flags: [String]) throws -> [String] {
            let plan = try check("swoole", flags)
            return try PECLBuild.arguments(defaults: ["--enable-brotli=yes", "--with-brotli-dir=no"],
                                           options: plan.buildOptions(flags), phpConfig: config)
        }
        let defaults = try arguments([])
        XCTAssertTrue(defaults.contains("--disable-brotli"))
        XCTAssertFalse(defaults.contains("--enable-brotli=yes"))
        XCTAssertEqual(try check("swoole", ["--enable-brotli"]).missing, ["brotli"])
        XCTAssertEqual(try check("swoole", ["--with-brotli-dir"]).missing, ["brotli"])
        XCTAssertEqual(try check("swoole", ["--enable-brotli", "--disable-brotli"]).missing, [])
        XCTAssertEqual(try check("openswoole").options, [])
        XCTAssertEqual(try PECLLibraries(package: "swoole", version: "4.8.13", options: [], brew: brew).options, [])
        XCTAssertEqual(try PECLLibraries(package: "swoole", version: "5.1.8", options: [], brew: brew).options, ["--disable-brotli"])
        let keg = try install("brotli", ["include/brotli/encode.h", "include/brotli/decode.h",
                                         "lib/libbrotlienc.dylib", "lib/libbrotlidec.dylib"])
        let detected = try arguments([])
        XCTAssertTrue(detected.contains("--with-brotli-dir=" + keg.path))
        XCTAssertFalse(detected.contains("--disable-brotli"))
        XCTAssertFalse(try arguments(["--disable-brotli"]).contains("--with-brotli-dir=" + keg.path))
        XCTAssertTrue(try arguments(["--with-brotli-dir=" + keg.path]).contains("--with-brotli-dir=" + keg.path))
    }

    func testSwooleOptionsAndOAuthUseOnlyCompatibleSDKProbes() throws {
        try tools()
        let sdk = try install("sdk", ["usr/include/curl/curl.h", "usr/include/curl/easy.h", "usr/lib/libcurl.tbd",
                                      "usr/include/sqlite3.h", "usr/lib/libsqlite3.tbd"])
        let flags = ["--enable-swoole-sqlite", "--enable-swoole-curl", "--disable-brotli"]
        let plan = try PECLLibraries(package: "swoole", version: "6.3.1", options: flags, brew: brew, sdk: sdk.path)
        XCTAssertTrue(plan.missing.isEmpty)
        XCTAssertTrue(plan.reused.contains("curl (macOS SDK)"))
        XCTAssertTrue(plan.reused.contains("sqlite (macOS SDK)"))
        XCTAssertEqual(try check("openswoole", flags + ["--enable-cares"]).missing, ["c-ares"])
        XCTAssertEqual(try check("swoole", ["--disable-brotli", "--enable-hook-curl"]).missing, [])
        for (version, missing) in [("2.0.10", []), ("2.0.9", ["curl"])] {
            let oauth = try PECLLibraries(package: "oauth", version: version, options: ["--with-curl"], brew: brew, sdk: sdk.path)
            XCTAssertEqual(oauth.missing, missing)
        }
    }

    func testVersionedDylibCustomPathAndHeaderValidation() throws {
        try tools()
        let prefix = try install("libyaml", ["include/yaml.h", "lib/libyaml-0.2.dylib", "lib/pkgconfig/yaml-0.1.pc"])
        let plan = try check("YAML")
        XCTAssertTrue(plan.missing.isEmpty)
        XCTAssertEqual(plan.options, ["--with-yaml=" + prefix.path])
        let env = try PECLBuild.dependencyEnvironment(plan.prefixes, brew: brew)
        XCTAssertEqual(env["CPPFLAGS"], "-I" + prefix.path + "/include")
        XCTAssertEqual(env["LDFLAGS"], "-L" + prefix.path + "/lib")
        XCTAssertEqual(env["PKG_CONFIG_PATH"], prefix.path + "/lib/pkgconfig")
        try fm.removeItem(at: prefix.appendingPathComponent("include/yaml.h"))
        XCTAssertEqual(try check("yaml").missing, ["libyaml"])
        XCTAssertThrowsError(try check("yaml", ["--with-yaml=" + prefix.path]))
        XCTAssertThrowsError(try check("yaml", ["--with-php-config=/tmp/other-php"]))
    }

    func testOpenSSLMajorDetectionReadsVersionedLinkageOnly() {
        XCTAssertEqual(PECLLibraries.sslMajor(in: "/usr/local/opt/openssl@4/lib/libssl.4.dylib (current version 4.0.0)"), 4)
        XCTAssertEqual(PECLLibraries.sslMajor(in: "@rpath/libcrypto.3.dylib"), 3)
        XCTAssertNil(PECLLibraries.sslMajor(in: "/usr/local/opt/libevent/lib/libevent_openssl-2.1.7.dylib"))
    }

    func testRejectsLibraryEscapingKegAndSimilarLibraryNames() throws {
        try tools()
        let keg = try install("zlib", ["include/zlib.h", "lib/libzstd.dylib"])
        let other = root.appendingPathComponent("outside.dylib")
        try Data().write(to: other)
        try fm.createSymbolicLink(at: keg.appendingPathComponent("lib/libz.dylib"), withDestinationURL: other)
        XCTAssertEqual(try check("memcache").missing, ["zlib"])
        XCTAssertEqual(try check("amqp").missing, ["rabbitmq-c"])
        XCTAssertEqual(try check("uuid").missing, ["util-linux"])
    }

    func testSharedHeadersAreStagedWithoutApplicationSupportSpaces() throws {
        let include = root.appendingPathComponent("Application Support/include")
        let header = include.appendingPathComponent("ext/igbinary/igbinary.h")
        try fm.createDirectory(at: header.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("igbinary".utf8).write(to: header)
        let overlay = try PECLBuild.stageIncludes([include], at: root.appendingPathComponent("source"))
        XCTAssertEqual(try String(contentsOf: overlay.appendingPathComponent("ext/igbinary/igbinary.h")), "igbinary")
        try fm.createSymbolicLink(at: include.appendingPathComponent("link"), withDestinationURL: header)
        XCTAssertThrowsError(try PECLBuild.checkHeaders(in: include))
        XCTAssertTrue(try PECLBuild.sandboxPath(root).hasPrefix("/private/") || !root.path.hasPrefix("/var/"))
    }
}
