import Foundation
import XCTest
@testable import BrewCore

final class PECLSourceRecipeTests: XCTestCase {
    private var root: URL!
    private var brew: Brew!
    private let fm = FileManager.default
    private let digest = "7f76964485c67dc4e1537fdfd4ad5c8772bcef501c5451b617e43f831034994e"
    private var formula: [String: Any] {
        [
            "name": "libyaml", "full_name": "libyaml", "tap": "homebrew/core", "disabled": false,
            "revision": 0, "versions": ["stable": "0.2.7"],
            "urls": ["stable": ["url": "https://github.com/yaml/libyaml/archive/refs/tags/0.2.7.tar.gz", "checksum": digest]],
            "build_dependencies": ["autoconf", "automake", "libtool"], "dependencies": [],
            "optional_dependencies": [], "recommended_dependencies": [], "test_dependencies": [],
            "uses_from_macos": [], "requirements": [], "patches": []
        ]
    }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        brew = Brew(executable: root.appendingPathComponent("bin/brew"))
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    private func files(in rack: String, _ paths: [String]) throws {
        for path in paths {
            let file = root.appendingPathComponent("Cellar/\(rack)/\(path)")
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("test".utf8).write(to: file)
            if path.hasPrefix("bin/") { try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
        }
    }

    private func builders() throws -> [String: URL] {
        try files(in: "autoconf/2.73", ["bin/autoconf", "bin/autoreconf", "bin/autom4te", "bin/autoheader", "share/autoconf/autom4te.cfg"])
        try files(in: "automake/1.18.1_1", ["bin/aclocal", "bin/automake"])
        try files(in: "libtool/2.6.2", ["bin/glibtool", "bin/glibtoolize", "share/aclocal/libtool.m4"])
        return try XCTUnwrap(brew.yamlBuildTools)
    }

    private func data(_ record: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["formulae": [record]])
    }

    func testUsesOnlyPinnedSourceAndExistingBuildTools() throws {
        let tools = try builders()
        let recipe = try Brew.yamlSource(data(formula), tools: tools)
        XCTAssertEqual(recipe.name, "dbbrew-libyaml@0.2.7")
        XCTAssertEqual(recipe.package, "libyaml")
        for tool in tools.values { XCTAssertTrue(recipe.ruby.contains(tool.path + "/bin")) }
        XCTAssertTrue(recipe.ruby.contains("system \"./bootstrap\""))
        XCTAssertTrue(recipe.ruby.contains("keg_only"))
        XCTAssertTrue(recipe.ruby.contains(digest))
        XCTAssertFalse(recipe.ruby.contains("depends_on"))
        XCTAssertEqual(brew.sourceCommand(recipe).arguments.suffix(2), ["--skip-link", "dbbrew/local/dbbrew-libyaml@0.2.7"])
        let aclocal = root.appendingPathComponent("Cellar/automake/1.18.1_1/bin/aclocal")
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: aclocal.path)
        XCTAssertNil(brew.yamlBuildTools)
    }

    func testRejectsMetadataAndToolPathChanges() throws {
        var tools = try builders()
        let modifications: [String: Any] = [
            "patches": ["unreviewed"], "revision": 1, "disabled": true, "tap": "other/tap",
            "versions": ["stable": "0.2.8"], "dependencies": ["another"], "build_dependencies": ["automake"],
            "urls": ["stable": ["url": "https://example.test/libyaml.tar.gz", "checksum": digest]]
        ]
        for (key, change) in modifications {
            var modified = formula
            modified[key] = change
            XCTAssertThrowsError(try Brew.yamlSource(data(modified), tools: tools), key)
        }
        let changedHash = String(decoding: try data(formula), as: UTF8.self)
            .replacingOccurrences(of: digest, with: String(repeating: "0", count: 64))
        XCTAssertThrowsError(try Brew.yamlSource(Data(changedHash.utf8), tools: tools))
        tools["libtool"] = root.appendingPathComponent("Cellar/libtool/2.6.2#bad")
        XCTAssertThrowsError(try Brew.yamlSource(data(formula), tools: tools))
    }

    func testNoFallbackForOtherUpgradesOrMissingTools() async throws {
        for (name, upgrades) in [("other", ["automake"]), ("libyaml", ["automake", "openssl@3"]),
                                 ("libyaml", []), ("libyaml", ["automake"])] {
            let result = try await brew.peclSourceRecipe(name, upgrades: upgrades)
            XCTAssertNil(result)
        }
    }

    func testReusesOnlyACompleteManagedYAMLKeg() throws {
        let name = "dbbrew-libyaml@0.2.7/0.2.7"
        try files(in: name, ["include/yaml.h", "lib/libyaml-0.2.dylib"])
        let receipt = root.appendingPathComponent("Cellar/\(name)/INSTALL_RECEIPT.json")
        func plan() throws -> PECLLibraries { try PECLLibraries(package: "yaml", version: "2.3.0", options: [], brew: brew) }
        XCTAssertTrue(try plan().missing.contains("libyaml"))
        try Data(#"{"source":{"tap":"other/tap"}}"#.utf8).write(to: receipt)
        XCTAssertTrue(try plan().missing.contains("libyaml"))
        try Data(#"{"source":{"tap":"dbbrew/local"}}"#.utf8).write(to: receipt)
        XCTAssertFalse(try plan().missing.contains("libyaml"))
        XCTAssertEqual(try plan().options, ["--with-yaml=" + receipt.deletingLastPathComponent().path])
    }
}
