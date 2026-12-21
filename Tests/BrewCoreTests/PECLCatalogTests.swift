import Foundation
import XCTest
@testable import BrewCore

final class PECLCatalogTests: XCTestCase {
    private let release = PECLRelease(package: "APCu", version: "5.1.28", stability: "stable")
    private let manifest = """
    <package><name>apcu</name><channel>pecl.php.net</channel>
    <version><release>5.1.28</release></version>
    <dependencies><required><php>
        <min>7.0.0-dev</min><max>8.5.99</max><exclude>8.5.3</exclude><exclude>8.5.9</exclude>
    </php></required></dependencies></package>
    """
    private let file = "rest/r/apcu/package.5.1.28.xml"
    private let metadata = """
    <r><p>apcu</p><c>pecl.php.net</c><v>5.1.28</v><f>4</f>
    <g>https://other.invalid/untrusted</g></r>
    """

    private func catalog(_ data: [String: String], archive: [UInt8] = [31, 139, 8, 0]) -> PECLCatalog {
        PECLCatalog { path, _ in
            if path == "get/apcu-5.1.28.tgz" { return Data(archive) }
            guard let xml = data[path] else { throw Problem("Unexpected path " + path) }
            return Data(xml.utf8)
        }
    }

    private func reject(_ operation: () async throws -> Void, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected failure", line: line)
        } catch {}
    }

    func testFullChannelRetainsMixedCaseWithoutAllowingPathSegments() async throws {
        let service = catalog(["rest/p/packages.xml": """
        <a><c>pecl.php.net</c><p>Zstd</p><p>APCu</p><p>apcu</p><p>some_new_name</p><p>../other</p></a>
        """])
        let packages = try await service.packages()
        XCTAssertEqual(packages, ["APCu", "some_new_name", "Zstd"])
        let unsafe = PECLCatalog { _, _ in XCTFail("Unexpected network request"); return Data() }
        for name in ["../redis", "redis?latest", "redis/code", "%2e", "-foo", "foo;"] {
            await reject { _ = try await unsafe.releases(for: name, phpVersion: "8.5.12") }
            await reject { try await unsafe.validate(PECLRelease(package: "APCu", version: name, stability: "stable"),
                                                     phpVersion: "8.5.12") }
        }
    }

    func testFilterUsesSelectedPackageAndReleaseBoundsIncludingExclusions() async throws {
        let service = catalog([
            "rest/p/apcu/info.xml": "<p><n>APCu</n><c>pecl.php.net</c><ca>File Formats</ca></p>",
            "rest/c/File%2BFormats/packagesinfo.xml": """
            <f xmlns="http://pear.php.net/dtd/rest.categorypackageinfo">
            <pi><p><n>other</n></p><a><r><v>6.0</v><s>stable</s></r></a></pi>
            <pi><p><n>APCu</n><c>pecl.php.net</c></p><?xml version="1.0" encoding="UTF-8" ?>
            <a xmlns="http://pear.php.net/dtd/rest.allreleases">
            <r><v>6.0.0RC1</v><s>beta</s></r><r><v>5.1.28</v><s>stable</s></r>
            <r><v>5.1.27</v><s>stable</s></r><r><v>5.1.26</v><s>stable</s></r>
            <r><v>5.1.25</v><s>stable</s></r><r><v>5.1.24</v><s>stable</s></r>
            </a>
            <deps><v>5.1.27</v><d>a:1:{s:3:"php";a:2:{s:3:"min";s:5:"7.0.0";s:3:"max";s:6:"8.4.99";}}</d></deps>
            <deps><v>6.0.0RC1</v><d>a:1:{s:3:"php";a:1:{s:3:"min";s:5:"8.5.0";}}</d></deps>
            <deps><v>5.1.26</v><d>a:1:{s:3:"php";a:1:{s:3:"min";s:5:"8.6.0";}}</d></deps>
            <deps><v>5.1.28</v><d>a:1:{s:3:&quot;php&quot;;a:1:{s:3:"min";s:9:"7.0.0-dev";}}</d></deps>
            <deps><v>5.1.25</v><d>a:1:{s:3:"php";a:1:{s:7:"exclude";s:6:"8.5.12";}}</d></deps>
            <deps><v>5.1.24</v><d>a:1:{s:3:"php";a:1:{s:7:"exclude";a:2:{i:0;s:5:"8.5.1";i:1;s:6:"8.5.12";}}}</d></deps>
            </pi></f>
            """
        ])
        let items = try await service.releases(for: "APCu", phpVersion: "8.5.12")
        XCTAssertEqual(items.map(\.version), ["6.0.0RC1", "5.1.28"])
        XCTAssertEqual(items.map(\.minimumPHP), ["8.5.0", "7.0.0-dev"])
        XCTAssertEqual(items.first?.stability, "beta")
    }

    func testMetadataCompatibilityIsRecheckedBeforeDownloading() async throws {
        let service = catalog([file: manifest])
        try await service.validate(release, phpVersion: "7.0.0")
        try await service.validate(release, phpVersion: "8.5.99")
        for version in ["5.6.40", "8.5.3", "8.5.9", "8.6.0"] {
            await reject { try await service.validate(release, phpVersion: version) }
        }
        for bad in [manifest.replacingOccurrences(of: "apcu", with: "other"),
                    manifest.replacingOccurrences(of: "5.1.28", with: "5.1.27"),
                    manifest.replacingOccurrences(of: "pecl.php.net", with: "unknown.invalid"),
                    manifest.replacingOccurrences(of: "<min>7.0.0-dev</min>", with: ""),
                    "<!DOCTYPE package [<!ENTITY a 'x'>]>" + manifest] {
            await reject { try await catalog([file: bad]).validate(release, phpVersion: "8.5.12") }
        }
    }

    func testLegacyAllReleasesFallbackAndLegacyManifest() async throws {
        let service = catalog([
            "rest/r/apcu/allreleases.xml": """
            <a><p>apcu</p><c>pecl.php.net</c><r><v>5.1.28</v><s>stable</s></r></a>
            """,
            file: """
            <package version="1.0"><name>APCu</name><release><version>5.1.28</version>
            <deps><dep type="php" rel="lt" version="8.5.0"/></deps></release></package>
            """
        ])
        let items = try await service.releases(for: "APCu", phpVersion: "8.4.0")
        XCTAssertEqual(items, [release])
        try await service.validate(release, phpVersion: "8.4.0")
        await reject { try await service.validate(release, phpVersion: "8.5.0") }
    }

    func testRequiredModulesIgnoreOptionalPackagesAndHandleConflicts() async throws {
        let xml = manifest.replacingOccurrences(of: "</required>", with: """
            <extension><name>json</name></extension>
            <extension><name>Zend OPcache</name><max>8.2.99</max><conflicts/></extension>
            <package><name>igbinary</name><channel>pecl.php.net</channel><min>3.1.0</min><max>4.0.0</max>
              <exclude>3.1.2</exclude><exclude>3.1.3</exclude></package>
            <package><name>Other</name><channel>pear.php.net</channel></package>
            </required>
            <optional><extension><name>zstd</name></extension></optional>
            """)
        let dependencies = try await catalog([file: xml]).requirements(release, phpVersion: "8.5.12")
        XCTAssertEqual(dependencies, [
            PECLRequirement(name: "json"),
            PECLRequirement(name: "Zend OPcache", maximum: "8.2.99", conflicting: true),
            PECLRequirement(name: "igbinary", package: "igbinary", minimum: "3.1.0", maximum: "4.0.0", excluded: ["3.1.2", "3.1.3"])
        ])
        let conflict = try XCTUnwrap(dependencies.first { $0.conflicting })
        XCTAssertFalse(conflict.allows("8.2.1"))
        XCTAssertTrue(conflict.allows("8.3.0"))
        let package = try XCTUnwrap(dependencies.last)
        XCTAssertFalse(package.allows("3.1.0RC2"))
        XCTAssertTrue(package.allows("3.1.0"))
        XCTAssertTrue(package.allows("3.1.0pl1"))
        XCTAssertFalse(package.allows("3.1.3"))
        XCTAssertFalse(package.allows("4.0.1"))
    }

    func testLegacyExtensionDependencyConstraints() async throws {
        let xml = """
        <package version="1.0"><name>apcu</name><release><version>5.1.28</version><deps>
        <dep type="ext" rel="gt" version="1.3.0">pdo</dep>
        <dep type="ext" optional="yes" rel="has">zstd</dep>
        <dep type="ext" rel="not">apc</dep>
        </deps></release></package>
        """
        let dependencies = try await catalog([file: xml]).requirements(release, phpVersion: "8.5.12")
        XCTAssertEqual(dependencies, [
            PECLRequirement(name: "pdo", minimum: "1.3.0", excluded: ["1.3.0"]),
            PECLRequirement(name: "apc", conflicting: true)
        ])
    }

    func testOnlyVerifiedArchiveIsWrittenAndNeverOverwritesExistingFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let info = "rest/r/apcu/5.1.28.xml"
        for bad in [metadata.replacingOccurrences(of: "apcu", with: "other"),
                    metadata.replacingOccurrences(of: "5.1.28", with: "5.1.27"),
                    metadata.replacingOccurrences(of: "<f>4", with: "<f>12"),
                    metadata.replacingOccurrences(of: "</r>", with: "<sha256>bad</sha256></r>"),
                    metadata.replacingOccurrences(of: "</r>", with: "<md5>bad</md5></r>")] {
            await reject { try await catalog([file: manifest, info: bad]).download(release, phpVersion: "8.5.12", to: url) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        let wrongType = catalog([file: manifest, info: metadata], archive: [1, 2, 3, 4])
        await reject { try await wrongType.download(release, phpVersion: "8.5.12", to: url) }
        let good = catalog([file: manifest, info: metadata])
        try await good.download(release, phpVersion: "8.5.12", to: url)
        XCTAssertEqual(try Data(contentsOf: url), Data([31, 139, 8, 0]))
        await reject { try await good.download(release, phpVersion: "8.5.12", to: url) }
    }

    func testLiveChannelWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["DBBREW_PECL_LIVE"] == "1" else {
            throw XCTSkip("Set DBBREW_PECL_LIVE=1 to query pecl.php.net")
        }
        let service = PECLCatalog(network: BrewNetwork())
        let packages = try await service.packages()
        let apcu = try XCTUnwrap(packages.first { $0.lowercased() == "apcu" })
        let versions = try await service.releases(for: apcu, phpVersion: "8.5.12")
        let chosen = try XCTUnwrap(versions.first { $0.stability == "stable" })
        XCTAssertNotNil(chosen.minimumPHP)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try await service.download(chosen, phpVersion: "8.5.12", to: url)
        XCTAssertGreaterThan(try Data(contentsOf: url).count, 1024)
        let xdebug = try await service.releases(for: "xdebug", phpVersion: "8.5.12")
        XCTAssertFalse(xdebug.contains { $0.version == "3.4.0" })
        XCTAssertTrue(xdebug.contains { $0.version == "3.5.0" })
        let bridge = PECLRelease(package: "apcu_bc", version: "1.0.5", stability: "stable")
        let dependencies = try await service.requirements(bridge, phpVersion: "8.5.12")
        XCTAssertTrue(dependencies.contains { $0.package?.lowercased() == "apcu" && $0.minimum == "5.1.2" })
    }
}
