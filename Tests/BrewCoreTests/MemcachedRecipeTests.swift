import XCTest
@testable import BrewCore

final class MemcachedRecipeTests: XCTestCase {
    private let openssl = URL(fileURLWithPath: "/usr/local/Cellar/openssl@4/4.0.3")
    private let pkgconf = URL(fileURLWithPath: "/usr/local/Cellar/pkgconf/2.5.1_1")
    private let event = URL(fileURLWithPath: "/usr/local/opt/dbbrew-libevent@2.1.13")
    private let checksum = String(repeating: "ae80", count: 16)
    private let eventSource = "https://github.com/libevent/libevent/releases/download/release-2.1.13-stable/libevent-2.1.13-stable.tar.gz"
    private let cacheSource = "https://www.memcached.org/files/memcached-1.6.47.tar.gz"

    private func formula(_ package: String) -> [String: Any] {
        let cache = package == "memcached"
        return [
            "name": package, "full_name": package, "tap": "homebrew/core", "disabled": false,
            "dependencies": cache ? ["openssl@4", "libevent"] : ["openssl@4"],
            "build_dependencies": ["pkgconf"], "test_dependencies": [], "uses_from_macos": [],
            "head_dependencies": ["build_dependencies": ["autoconf", "automake", "pkgconf"]],
            "versions": ["stable": cache ? "1.6.47" : "2.1.13"],
            "urls": ["stable": ["url": cache ? cacheSource : eventSource, "checksum": checksum]],
            "bottle": ["stable": ["manifest_sha256": String(repeating: "f", count: 64)]]
        ]
    }

    private func info(_ formulae: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["formulae": formulae, "casks": []])
    }

    func testLibeventUsesKegOnlySourceAndExistingOpenSSLInSuperenv() throws {
        let data = try info([formula("memcached"), formula("libevent")])
        let result = try LocalRecipe.make(package: "libevent", info: data, openssl: openssl, pkgconf: pkgconf, libevent: nil)
        XCTAssertEqual(result.package, "libevent")
        XCTAssertEqual(result.name, "dbbrew-libevent@2.1.13")
        XCTAssertEqual(result.version, "2.1.13")
        for value in ["class DbbrewLibeventAT2113 < Formula", eventSource, checksum, "keg_only",
                      openssl.path, pkgconf.path, "PKG_CONFIG_PATH", "HOMEBREW_INCLUDE_PATHS",
                      "HOMEBREW_LIBRARY_PATHS", "--enable-openssl", "make"] {
            XCTAssertTrue(result.ruby.contains(value), value)
        }
        for value in ["depends_on", "bottle", "manifest_sha256", ":versioned_formula", "--ignore-dependencies",
                      "--with-libevent", "autoconf", "automake", cacheSource] {
            XCTAssertFalse(result.ruby.contains(value), value)
        }
    }

    func testMemcachedUsesProposedLibeventPrefixAndTLSWithoutRequiringFilesOnDisk() throws {
        let data = try info([formula("libevent"), formula("memcached")])
        let result = try LocalRecipe.make(package: "memcached", info: data, openssl: openssl, pkgconf: pkgconf, libevent: event)
        XCTAssertEqual(result.package, "memcached")
        XCTAssertEqual(result.name, "dbbrew-memcached@1.6.47")
        XCTAssertEqual(result.version, "1.6.47")
        for value in ["class DbbrewMemcachedAT1647 < Formula", cacheSource, checksum, "keg_only",
                      openssl.path, pkgconf.path, event.path, "--enable-tls", "--with-libevent="] {
            XCTAssertTrue(result.ruby.contains(value), value)
        }
        XCTAssertFalse(result.ruby.contains("depends_on"))
        XCTAssertFalse(result.ruby.contains("manifest_sha256"))
        XCTAssertThrowsError(try LocalRecipe.make(package: "memcached", info: data, openssl: openssl, pkgconf: pkgconf, libevent: nil))
    }

    private func reject(_ data: Data, package: String = "memcached", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try LocalRecipe.make(package: package, info: data, openssl: openssl, pkgconf: pkgconf, libevent: event),
                             file: file, line: line) { error in
            XCTAssertTrue(error is Problem, file: file, line: line)
        }
    }

    func testRejectsUnexpectedMetadataAndDependencies() throws {
        let cache = formula("memcached")
        reject(Data("invalid".utf8))
        reject(try info([cache]), package: "other")
        reject(try info([formula("libevent")]))
        reject(try info([cache, cache]))
        let changes: [String: Any] = [
            "tap": "someone/core", "full_name": "someone/core/memcached", "disabled": true,
            "dependencies": ["openssl@4", "libevent", "other"], "build_dependencies": ["pkgconf", "other"],
            "test_dependencies": ["other"], "optional_dependencies": ["other"], "recommended_dependencies": ["other"],
            "uses_from_macos": ["other"], "versions": ["stable": "1.6.47\";exit"]
        ]
        for (key, value) in changes {
            var changed = cache
            changed[key] = value
            reject(try info([changed]))
        }
    }

    func testRejectsRedirectedOrMismatchedSourceAndBadChecksum() throws {
        for url in [cacheSource.replacingOccurrences(of: "https:", with: "http:"),
                    cacheSource.replacingOccurrences(of: ".org/", with: ".org.example.com/"),
                    cacheSource.replacingOccurrences(of: ".org/", with: ".org@evil.example.org/"),
                    cacheSource.replacingOccurrences(of: "1.6.47", with: "1.6.48"),
                    cacheSource + "?foo", cacheSource + "#fragment", cacheSource + "\n", eventSource] {
            var changed = formula("memcached")
            changed["urls"] = ["stable": ["url": url, "checksum": checksum]]
            reject(try info([changed]))
        }
        var libevent = formula("libevent")
        let wrongRelease = eventSource.replacingOccurrences(of: "release-2.1.13", with: "release-2.1.12")
        libevent["urls"] = ["stable": ["url": wrongRelease, "checksum": checksum]]
        reject(try info([libevent]), package: "libevent")
        for bad in ["", String(checksum.dropLast()), checksum + "0", checksum + "\n", String(repeating: "g", count: 64)] {
            var changed = formula("memcached")
            changed["urls"] = ["stable": ["url": cacheSource, "checksum": bad]]
            reject(try info([changed]))
        }
    }

    func testRejectsRemoteOrUnsafeBuildPathsBeforeGeneratingRuby() throws {
        let data = try info([formula("memcached")])
        let unsafe = ["/tmp/keg'quoted", "/keg/#{exit}", "/tmp/../keg", "/tmp/keg:other",
                      "/tmp/a b", "/tmp/keg\n", "/tmp/$(exit)"].map { URL(fileURLWithPath: $0) }
            + [try XCTUnwrap(URL(string: "https://host.example/keg")), try XCTUnwrap(URL(string: "file://other.example/keg"))]
        for url in unsafe {
            for (ssl, tool, lib) in [(url, pkgconf, event), (openssl, url, event), (openssl, pkgconf, url)] {
                XCTAssertThrowsError(try LocalRecipe.make(package: "memcached", info: data, openssl: ssl, pkgconf: tool, libevent: lib), url.absoluteString)
            }
        }
    }
}

