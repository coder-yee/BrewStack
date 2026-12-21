import Darwin
import Foundation
import XCTest
@testable import BrewCore

final class ManagedHostsTests: XCTestCase {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("dbbrew-hosts-\(UUID().uuidString)", isDirectory: true)
    private var file: URL { root.appendingPathComponent("fixture.txt") }
    private let begin = "# BEGIN db-brew-server:hosts"
    private let end = "# END db-brew-server:hosts"
    private let entry = "127.0.0.1\tlocalhost.php # db-brew-server:hosts"
    private let original = Data("127.0.0.1 localhost\n::1 localhost\n# keep localhost.php as a comment\n".utf8)

    override func setUpWithError() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
    }

    func testPayloadCanonicalizesSharedDomainsAcrossServices() throws {
        let request = try ManagedHosts.payload(["Z.test", "localhost.PHP", "a.test", "z.TEST", "localhost.php"])
        XCTAssertEqual(request, Data("a.test\nlocalhost.php\nz.test".utf8))
        XCTAssertEqual(try ManagedHosts.payload([]), Data())
    }

    func testSiteSyncPreservesSystemLocalhostAndManagesSingleLabelAliases() throws {
        let existing = String(decoding: original, as: UTF8.self)
        let local = Site(host: "LOCALHOST", root: root.path, php: "")
        let alias = Site(host: "Hello", root: root.path, php: "")
        XCTAssertEqual(try Web.hosts(existing: existing, sites: [local]), existing)
        let updated = try Web.hosts(existing: existing, sites: [local, alias, alias])
        XCTAssertEqual(updated, existing + "\(begin)\n127.0.0.1\thello # db-brew-server:hosts\n\(end)\n")
        XCTAssertEqual(try Web.hosts(existing: updated, sites: [local]), existing)
        XCTAssertThrowsError(try Web.hosts(existing: "192.0.2.1 hello\n", sites: [local, alias]))
    }

    func testPayloadByteLimitIncludesSeparators() throws {
        // 259 names of 252 bytes plus 258 LFs and ten additional letters = 65,536.
        func names(longer: Int) -> [String] {
            let label = String(repeating: "a", count: 63)
            return (0..<259).map { i in
                let first = String(format: "%03d", i) + String(repeating: "b", count: 60)
                let last = String(repeating: "c", count: i < longer ? 61 : 60)
                return [first, label, label, last].joined(separator: ".")
            }
        }
        let limit = try ManagedHosts.payload(names(longer: 10))
        XCTAssertEqual(limit.count, 65_536)
        let oversized = names(longer: 11)
        XCTAssertThrowsError(try ManagedHosts.payload(oversized))
        XCTAssertThrowsError(try ManagedHosts.updated(original, payload: Data(oversized.joined(separator: "\n").utf8)))
    }

    func testIndependentDomainsOnlyOnBothSidesOfTheRequest() throws {
        let invalid = ["localhost", "LOCALHOST", "127.0.0.1", "::1", "https://a.test", "a.test:80",
                       "*.test", "a.test/b", "-a.test", "a-.test", "a..test", "a.test.", ".test",
                       "a test", "a.test\tb.test", "# injected", "a.test\0b.test", "a.test\r",
                       "a.test\n", "\na.test", "a.test\n\nb.test", "a.test\r\nb.test",
                       "a.test # x", "域名.test", String(repeating: "x", count: 64) + ".test"]
        for name in invalid {
            XCTAssertThrowsError(try ManagedHosts.payload([name]), name)
            XCTAssertThrowsError(try ManagedHosts.updated(original, payload: Data(name.utf8)), name)
        }
        XCTAssertThrowsError(try ManagedHosts.payload([""]))
        XCTAssertThrowsError(try ManagedHosts.payload(["a.test\nb.test"]))
        XCTAssertThrowsError(try ManagedHosts.updated(original, payload: Data([0xff, 0xfe])))
        for noncanonical in ["A.test", "z.test\na.test", "a.test\na.test"] {
            XCTAssertThrowsError(try ManagedHosts.updated(original, payload: Data(noncanonical.utf8)))
        }
    }

    func testAddRenameAndRemoveOnlyTheManagedBlock() throws {
        let request = try ManagedHosts.payload(["localhost.php"])
        let added = try ManagedHosts.updated(original, payload: request)
        XCTAssertEqual(added, original + Data("\(begin)\n\(entry)\n\(end)\n".utf8))
        XCTAssertEqual(try ManagedHosts.updated(added, payload: request), added)
        let renamed = try ManagedHosts.updated(added, payload: ManagedHosts.payload(["shop.test"]))
        XCTAssertEqual(renamed, original + Data("\(begin)\n127.0.0.1\tshop.test # db-brew-server:hosts\n\(end)\n".utf8))
        XCTAssertEqual(try ManagedHosts.updated(renamed, payload: Data()), original)
        XCTAssertEqual(try ManagedHosts.updated(original, payload: Data()), original)
    }

    func testUnmanagedBytesSurviveCRLFCommentsAndMissingFinalLF() throws {
        let request = try ManagedHosts.payload(["localhost.php"])
        for text in ["", "# note\r\n::1 localhost\r\n", "127.0.0.1 localhost", "# 中文\n# e\u{301}\r\n# end"] {
            let initial = Data(text.utf8)
            let result = try ManagedHosts.updated(initial, payload: request)
            XCTAssertEqual(try ManagedHosts.updated(result, payload: request), result)
            XCTAssertEqual(try ManagedHosts.updated(result, payload: Data()), initial)
        }
        let prefix = "# keep\r\n", suffix = "192.0.2.3 foo.test # local"
        let middle = Data("\(prefix)\(begin)\r\n\(entry)\r\n\(end)\r\n\(suffix)".utf8)
        XCTAssertEqual(try ManagedHosts.updated(middle, payload: Data()), Data((prefix + suffix).utf8))
    }

    func testRejectsConflictingManualAliasesAndDamagedBlocks() throws {
        let request = try ManagedHosts.payload(["localhost.php"])
        for mapping in ["127.0.0.1 localhost.php", "192.0.2.1 a.test LOCALHOST.PHP. # manually mapped",
                        "::1\tlocalhost.php\tlocalhost"] {
            XCTAssertThrowsError(try ManagedHosts.updated(Data(mapping.utf8), payload: request), mapping)
        }
        let block = "\(begin)\n\(entry)\n\(end)\n"
        let corrupt = [begin, end, block + block, "\(end)\n\(begin)", "\(begin)\n\(entry)\n\(entry)\n\(end)",
                       "\(begin)\n# unexpected\n\(end)", entry, "# unexpected\0", "a\rb",
                       block.replacingOccurrences(of: "127.0.0.1", with: "10.0.0.1")]
        for text in corrupt {
            XCTAssertThrowsError(try ManagedHosts.updated(Data(text.utf8), payload: Data()), text)
        }
        XCTAssertThrowsError(try ManagedHosts.updated(Data([0xff]), payload: Data()))
    }

    func testTemporaryFilePreservesPermissionsAndAvoidsUnnecessaryRewrites() throws {
        try original.write(to: file)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        let request = try ManagedHosts.payload(["localhost.php"])
        XCTAssertTrue(try ManagedHosts.update(file: file.path, payload: request, owner: getuid()))
        XCTAssertEqual(try Data(contentsOf: file), try ManagedHosts.updated(original, payload: request))
        let before = try fm.attributesOfItem(atPath: file.path)
        XCTAssertEqual((before[.posixPermissions] as? NSNumber)?.intValue, 0o640)
        XCTAssertEqual((before[.ownerAccountID] as? NSNumber)?.uint32Value, getuid())
        XCTAssertFalse(try ManagedHosts.update(file: file.path, payload: request, owner: getuid()))
        let after = try fm.attributesOfItem(atPath: file.path)
        XCTAssertEqual(before[.systemFileNumber] as? NSNumber, after[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(before[.modificationDate] as? Date, after[.modificationDate] as? Date)
        XCTAssertTrue(try ManagedHosts.update(file: file.path, payload: Data(), owner: getuid()))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [file.lastPathComponent])
    }

    func testFileRejectsWrongOwnerSymlinksAndNonRegularFiles() throws {
        let request = try ManagedHosts.payload(["localhost.php"])
        let alias = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: file)
        XCTAssertThrowsError(try ManagedHosts.update(file: alias.path, payload: request, owner: getuid()))
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        try original.write(to: file)
        XCTAssertThrowsError(try ManagedHosts.update(file: alias.path, payload: request, owner: getuid()))
        XCTAssertThrowsError(try ManagedHosts.update(file: root.path, payload: request, owner: getuid()))
        XCTAssertThrowsError(try ManagedHosts.update(file: file.path, payload: request, owner: getuid() ^ 1))
        try fm.setAttributes([.posixPermissions: 0o664], ofItemAtPath: file.path)
        XCTAssertThrowsError(try ManagedHosts.update(file: file.path, payload: request, owner: getuid()))
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        let hardLink = root.appendingPathComponent("hardlink")
        try fm.linkItem(at: file, to: hardLink)
        XCTAssertThrowsError(try ManagedHosts.update(file: file.path, payload: request, owner: getuid()))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: alias.path), file.path)
    }

    func testRejectedFileUpdatesLeaveNoChangedBytesOrTemporaryFiles() throws {
        let request = try ManagedHosts.payload(["localhost.php"])
        for bytes in [Data("::1 LOCALHOST.PHP.\n".utf8), Data("\(begin)\n".utf8), Data([0xff])] {
            try bytes.write(to: file)
            XCTAssertThrowsError(try ManagedHosts.update(file: file.path, payload: request, owner: getuid()))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [file.lastPathComponent])
        }
    }
}
