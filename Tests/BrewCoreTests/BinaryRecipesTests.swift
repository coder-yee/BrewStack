import XCTest
@testable import BrewCore

final class BinaryRecipesTests: XCTestCase {
    private let brew = Brew(executable: URL(fileURLWithPath: "/fixture/bin/brew"))
    private let empty = Data(#"{"formulae":[]}"#.utf8)

    func testUnrelatedServiceAndVersionPinsDoNotReceiveUnrequestedBinaries() throws {
        for name in ["php", "mongodb-community@8.0", "mysql@8.4", "mariadb@10.11", "vendor/tap/mysql"] {
            XCTAssertNil(try brew.binaryRecipe(for: name, info: empty))
        }
    }

    #if arch(x86_64)
    func testMongoUsesTheVerifiedIntelServerWithoutTouchingTheGlobalTap() throws {
        let brew = try sqlFixture()
        let recipe = try XCTUnwrap(brew.binaryRecipe(for: "mongodb-community", info: empty))
        XCTAssertEqual(recipe.package, "mongodb-community")
        XCTAssertEqual(recipe.version, "9.0.9")
        let command = brew.sourceCommand(recipe)
        let variant = Brew.mongoNeedsLLVM ? "llvm-" : ""
        XCTAssertEqual(command.arguments, ["install", "--formula", "--skip-link", "dbbrew/local/dbbrew-\(variant)mongodb-community@9.0.9"])
        XCTAssertEqual(recipe.ruby.contains("install_name_tool"), Brew.mongoNeedsLLVM)
        XCTAssertEqual(command.executable, brew.executable)
        XCTAssertEqual(command.recipe, recipe)
    }

    func testNativeSQLBuildsKeepServerClientAndInitializationInTheVersionedKeg() throws {
        let brew = try sqlFixture()
        let info = Data("{\"formulae\":[\(maria),\(mysql)]}".utf8)
        let mariaRecipe = try XCTUnwrap(brew.binaryRecipe(for: "mariadb", info: info))
        let mysqlRecipe = try XCTUnwrap(brew.binaryRecipe(for: "mysql", info: info))
        XCTAssertEqual(mariaRecipe.name, "dbbrew-mariadb@13.1.2")
        XCTAssertEqual(mysqlRecipe.name, "dbbrew-mysql@26.10.0.1")
        XCTAssertTrue(mariaRecipe.ruby.contains("class DbbrewMariadbAT1312 < Formula"))
        XCTAssertTrue(mariaRecipe.ruby.contains("mariadbd mariadb mariadb-install-db"))
        XCTAssertTrue(mysqlRecipe.ruby.contains("class DbbrewMysqlAT261001 < Formula"))
        XCTAssertTrue(mysqlRecipe.ruby.contains("mysqld mysql"))
        XCTAssertTrue(mysqlRecipe.ruby.contains("-include type_traits -include new"))
        XCTAssertTrue(mysqlRecipe.ruby.contains("health_monitor_util.cc"))
        XCTAssertTrue(mysqlRecipe.ruby.contains("#include <sys/time.h>"))
        for recipe in [mysqlRecipe, mariaRecipe] {
            XCTAssertTrue(recipe.ruby.contains("keg_only"))
            XCTAssertTrue(recipe.ruby.contains("-DMYSQL_DATADIR=#{prefix}/var/mysql"))
            XCTAssertFalse(recipe.ruby.contains("post_install"))
            XCTAssertEqual(brew.sourceCommand(recipe).arguments,
                           ["install", "--formula", "--skip-link", "dbbrew/local/\(recipe.name)"])
        }
    }

    func testSQLBuildsRequireAnUnambiguousMatchForTheReviewedSourceArchive() throws {
        let brew = try sqlFixture()
        for untrusted in [
            maria.replacingOccurrences(of: "homebrew/core", with: "third/party"),
            maria.replacingOccurrences(of: "false", with: "true"),
            maria.replacingOccurrences(of: "archive.mariadb.org", with: "other.example"),
            maria.replacingOccurrences(of: "097bf", with: "197bf"),
            maria.replacingOccurrences(of: "13.1.2", with: "13.1.3"),
            maria + "," + maria
        ] {
            let info = Data("{\"formulae\":[\(untrusted)]}".utf8)
            XCTAssertNil(try brew.binaryRecipe(for: "mariadb", info: info))
        }
        XCTAssertNil(try brew.binaryRecipe(for: "mysql", info: empty))
        XCTAssertNil(try brew.binaryRecipe(for: "mysql", info: Data("malformed".utf8)))
    }

    func testMissingOrUnlinkedBuildToolsDoNotSelectAnUnusableRecipe() throws {
        let info = Data("{\"formulae\":[\(maria),\(mysql)]}".utf8)
        XCTAssertNil(try brew.binaryRecipe(for: "mysql", info: info))
        let local = try sqlFixture()
        try FileManager.default.removeItem(at: local.prefix.appendingPathComponent("opt/llvm"))
        XCTAssertNil(try local.binaryRecipe(for: "mysql", info: info))
        XCTAssertNotNil(try local.binaryRecipe(for: "mariadb", info: info))
        try FileManager.default.removeItem(at: local.prefix.appendingPathComponent("opt/openssl@3"))
        XCTAssertNil(try local.binaryRecipe(for: "mariadb", info: info))
    }

    private func sqlFixture() throws -> Brew {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at: root.appendingPathComponent("opt"), withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let packages: [(String, String, [String])] = [
            ("cmake", "4.4.4", ["bin/cmake"]), ("ninja", "1.13.2", ["bin/ninja"]),
            ("pkgconf", "3.0.8", ["bin/pkg-config"]), ("fmt", "12.2.0", ["include/fmt/args.h"]),
            ("openssl@3", "3.6.4", ["include/openssl/ssl.h", "lib/libssl.dylib", "lib/libcrypto.dylib"]),
            ("llvm", "23.1.1", ["bin/clang", "bin/clang++", "include/c++/v1/string",
                               "lib/c++/libc++.dylib", "lib/unwind/libunwind.dylib",
                               "lib/c++/libc++.1.dylib", "lib/c++/libc++abi.1.dylib", "lib/unwind/libunwind.1.dylib"])
        ]
        for (name, version, files) in packages {
            let keg = root.appendingPathComponent("Cellar/\(name)/\(version)")
            for file in files {
                let path = keg.appendingPathComponent(file)
                try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: path)
                if file.hasPrefix("bin/") {
                    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
                }
            }
            try fm.createSymbolicLink(at: root.appendingPathComponent("opt/\(name)"), withDestinationURL: keg)
        }
        return Brew(executable: root.appendingPathComponent("bin/brew"))
    }

    private let maria = #"""
    {"name":"mariadb","full_name":"mariadb","tap":"homebrew/core","disabled":false,
     "versions":{"stable":"13.1.2"},"urls":{"stable":{
       "url":"https://archive.mariadb.org/mariadb-13.1.2/source/mariadb-13.1.2.tar.gz",
       "checksum":"097bf3b7692ebbe8106a854af4ada1f4ecb0759c93ebd946b536fe9ef78eaa7a"}}}
    """#
    private let mysql = #"""
    {"name":"mysql","full_name":"mysql","tap":"homebrew/core","disabled":false,
     "versions":{"stable":"26.10.0.1"},"urls":{"stable":{
       "url":"https://cdn.mysql.com/Downloads/MySQL-26.10/mysql-26.10.0.1.tar.gz",
       "checksum":"3d91f6b127ffd2fbd04794c1a11a364a4c73f89c8c44d1e2a07f5661a1b7a46a"}}}
    """#
    #endif
}
