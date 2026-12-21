import Foundation
import XCTest
@testable import BrewCore

final class PECLBuildTests: XCTestCase {
    private let phpConfig = URL(fileURLWithPath: "/opt/homebrew/Cellar/php@8.5/8.5.12/bin/php-config")

    private func package(_ body: String) throws -> PECLBuild.Manifest {
        let text = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://pear.php.net/dtd/package-2.0">
            <name>pecl_http</name><channel>pecl.php.net</channel>
            <version><release>4.3.1</release></version>
            \(body)
        </package>
        """
        return try PECLBuild.Manifest(xml: Data(text.utf8), package: "PECL_HTTP", version: "4.3.1")
    }

    func testManifestSupportsDifferentModuleNameAndOptions() throws {
        let manifest = try package("""
            <providesextension>http</providesextension>
            <extsrcrelease>
                <configureoption name="enable-check" default="no"/>
                <configureoption name="with-lib" default="autodetect"/>
                <configureoption name="with-unset"/>
            </extsrcrelease>
            """)
        XCTAssertFalse(manifest.zend)
        XCTAssertEqual(manifest.module, "http")
        XCTAssertEqual(manifest.defaults, ["--enable-check=no", "--with-lib=autodetect"])
        let args = try PECLBuild.arguments(defaults: manifest.defaults,
                                           options: ["--disable-check", "--with-lib=/opt/homebrew/opt/mylib"],
                                           phpConfig: phpConfig)
        XCTAssertEqual(args, ["--with-php-config=" + phpConfig.path, "--disable-check", "--with-lib=/opt/homebrew/opt/mylib"])
    }

    func testZendAndLegacyFormatsAndIncorrectIdentities() throws {
        XCTAssertTrue(try package("<zendextsrcrelease/>").zend)
        let legacy = Data("<package><name>X</name><release><version>1.0</version></release></package>".utf8)
        XCTAssertNoThrow(try PECLBuild.Manifest(xml: legacy, package: "x", version: "1.0"))
        XCTAssertThrowsError(try PECLBuild.Manifest(xml: legacy, package: "x", version: "2.0"))
        XCTAssertThrowsError(try PECLBuild.Manifest(xml: legacy, package: "y", version: "1.0"))
    }

    func testConfigureOptionsCannotChangeTargetPHPOrContainShellInstructions() throws {
        for value in ["--with-php-config=/other/bin/php-config", "--without-php-config", "--prefix=/usr/local",
                      "--with-lib=$(pwd)", "--enable-fake; echo", "--enable-fake\n", "CC=cc", "-h"] {
            XCTAssertThrowsError(try PECLBuild.arguments(defaults: [], options: [value], phpConfig: phpConfig), value)
            XCTAssertThrowsError(try PECLBuild.arguments(defaults: [value], options: [], phpConfig: phpConfig), value)
        }
    }

    func testRejectUnsafeArchivesBeforeExtraction() throws {
        let row = "-rw-r--r--  0 1000   1000    35952 Dec  7  2025 "
        XCTAssertNoThrow(try PECLBuild.checkListing(row + "package.xml\n" + row + "apcu-5.1.28/config.m4"))
        for path in ["/tmp/evil", "../escape", "module/../../escape", "module/escape\\nname"] {
            XCTAssertThrowsError(try PECLBuild.checkListing(row + path))
        }
        for type in ["l", "h", "c", "b", "p"] {
            XCTAssertThrowsError(try PECLBuild.checkListing(type + row.dropFirst() + "link"))
        }
        XCTAssertThrowsError(try PECLBuild.checkListing(row + "dup\n" + row + "dup"))
        XCTAssertThrowsError(try PECLBuild.checkListing(row.replacingOccurrences(of: "35952", with: "1073741825") + "file"))
    }

    func testNestedFileChecksumPrecedesBuild() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("src"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest = try package("""
            <contents><dir name="/"><dir name="src">
                <file name="test.c" md5sum="900150983cd24fb0d6963f7d28e17f72"/>
            </dir></dir></contents>
            """)
        let file = folder.appendingPathComponent("src/test.c")
        try Data("abc".utf8).write(to: file)
        XCTAssertNoThrow(try manifest.verify(in: folder))
        try Data("changed".utf8).write(to: file)
        XCTAssertThrowsError(try manifest.verify(in: folder))
    }
}
