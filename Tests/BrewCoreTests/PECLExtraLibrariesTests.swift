import Foundation
import XCTest
@testable import BrewCore

final class PECLExtraLibrariesTests: XCTestCase {
    private func names(_ package: String, _ flags: [String: String] = [:]) -> [String] {
        PECLExtraLibraries.requirements(package: package, version: "1.0.3", flags: flags).map(\.name)
    }

    func testOptionalProbesDoNotInstallEveryHTTPClientOrCodec() {
        XCTAssertEqual(names("pecl_http"), ["zlib"])
        XCTAssertEqual(names("pecl_http", ["with-http-libcurl-dir": "yes", "with-http-libevent-dir": "no",
                                           "with-http-libidn2-dir": "yes"]), ["zlib", "curl", "libidn2"])
        XCTAssertEqual(names("OAuth"), [])
        XCTAssertEqual(names("oauth", ["with-curl": "yes"]), ["curl"])
        XCTAssertEqual(names("yac", ["with-system-lz4": "no"]), [])
        XCTAssertEqual(names("yac", ["with-system-lz4": "yes"]), ["lz4"])
        XCTAssertEqual(names("imap", ["with-kerberos": "no"]), [])
        XCTAssertEqual(names("unknown", ["with-library": "custom"]), [])
    }

    func testKnownDependenciesUseTheLibraryFormula() {
        XCTAssertEqual(names("uv"), ["libuv"])
        XCTAssertEqual(names("gnupg"), ["gpgme"])
        XCTAssertEqual(names("intl"), ["icu4c@79"])
        XCTAssertEqual(names("xmldiff"), ["libxml2"])
        XCTAssertEqual(names("mcrypt"), [])
    }

    func testExternalSDKPrefixesAndMissingHeaderDiagnostics() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let brew = Brew(executable: root.appendingPathComponent("bin/brew"))
        defer { try? fm.removeItem(at: root) }
        for (package, header) in [("imap", "include/c-client/rfc822.h"), ("mcrypt", "include/mcrypt.h")] {
            let option = "with-" + package
            let file = root.appendingPathComponent(header)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
            XCTAssertEqual(try PECLExtraLibraries.verifySDK(package: package, flags: [:], brew: brew),
                           "--\(option)=\(root.path)")
            XCTAssertNil(try PECLExtraLibraries.verifySDK(package: package, flags: [option: root.path], brew: brew))
            let bad = root.appendingPathComponent("missing").path
            XCTAssertThrowsError(try PECLExtraLibraries.verifySDK(package: package, flags: [option: bad], brew: brew)) {
                XCTAssertTrue($0.localizedDescription.contains("--\(option)="))
            }
        }
    }
}
