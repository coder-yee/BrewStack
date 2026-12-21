import Foundation
import XCTest
@testable import BrewCore

final class DatabaseConfigurationTests: XCTestCase {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("配置 \(UUID())")

    override func tearDownWithError() throws {
        if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
    }

    private func config(_ kind: DatabaseKind) -> DatabaseConfiguration {
        DatabaseConfiguration(kind: kind, runtime: root.appendingPathComponent(kind.rawValue))
    }

    func testFilesPersistBeforeDatabaseExistsAndRejectStaleSaves() throws {
        for (kind, name, text) in [(DatabaseKind.mysql, "my.cnf", "[mysqld]\nmax-connections=47\n"),
                                   (.mariadb, "my.cnf", "[mysqld]\ninnodb_buffer_pool_size = 128M\n"),
                                   (.postgresql, "postgresql.conf", "work_mem = '8MB'\nmax_connections=47\n"),
                                   (.redis, "redis.conf", "timeout 23\nmaxmemory 128mb\nsave 900 1\nsave 300 10\n"),
                                   (.mongodb, "mongod.conf", "storage:\n  wiredTiger:\n    engineConfig:\n      cacheSizeGB: 0.37\n")] {
            let file = config(kind)
            XCTAssertEqual(file.file.lastPathComponent, name)
            XCTAssertEqual(try file.load(), file.defaults)
            XCTAssertNoThrow(try file.validate(file.defaults))
            try file.replace(text, expecting: file.defaults)
            XCTAssertEqual(try config(kind).load(), text)
            XCTAssertThrowsError(try file.replace(file.defaults, expecting: file.defaults))
            XCTAssertEqual(try file.load(), text)
            let attributes = try fm.attributesOfItem(atPath: file.file.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: file.file.deletingLastPathComponent().path), [name])
        }
    }

    func testEachEngineActuallyReceivesFileAndNoHardcodedTuningOverride() throws {
        for kind in [DatabaseKind.mysql, .mariadb] {
            let file = config(kind)
            let managed = ["--datadir=/data store", "--socket=/private/db.sock", "--bind-address=127.0.0.1", "--port=31004"]
            let args = try file.arguments(["--no-defaults"] + managed +
                ["--innodb-buffer-pool-size=64M", "--max-connections=32", "--performance-schema=OFF"])
            XCTAssertEqual(args, ["--defaults-file=" + file.file.path] + managed)
        }
        let pg = config(.postgresql)
        let base = ["-D", "/data store", "-h", "127.0.0.1", "-p", "31004", "-c", "unix_socket_directories="]
        XCTAssertEqual(try pg.arguments(base + ["-c", "shared_buffers=32MB", "-c", "max_connections=32"]),
                       base + ["-c", "config_file=" + pg.file.path])
        let redis = config(.redis)
        let redisArgs = ["--bind", "127.0.0.1", "--dir", "/data store", "--protected-mode", "yes"]
        XCTAssertEqual(try redis.arguments(redisArgs), [redis.file.path] + redisArgs)
        let mongo = config(.mongodb)
        let mongoArgs = ["--dbpath", "/data store", "--bind_ip", "127.0.0.1", "--nounixsocket"]
        XCTAssertEqual(try mongo.arguments(mongoArgs + ["--wiredTigerCacheSizeGB", "0.3"]),
                       ["--config", mongo.file.path] + mongoArgs)
    }

    func testRefuseManagedSettingsAndMalformedDirectivesWithoutWriting() throws {
        let invalidConfigurations: [(DatabaseKind, [String])] = [
            (.mysql, ["[mysqld]\nport=3306", "[mysqld]\n!include /tmp/etc", "[mysqld]\nskip-grant-tables=ON",
                      "[mysqld]\nplugin-load-add=plugin", "max_connections=41", "[mysqld]\nmax_connections=bad"]),
            (.mariadb, ["[mysqld]\nsocket=/tmp/other", "[mysqld]\nbind-address=0.0.0.0", "[mysqld]\ninit_file=/tmp/file"]),
            (.postgresql, ["include 'other.conf'", "shared_preload_libraries='a'", "hba_file='b'", "port=8888",
                           "shared_buffers=2MB\nshared_buffers=10MB", "max_connections = -1"]),
            (.redis, ["appendonly yes", "save \"\"", "aclfile secret", "requirepass a", "user default on nopass", "loadmodule a", "dir /tmp",
                      "bind 0.0.0.0", "port 9909", "timeout -1", "timeout 42\ninclude x", "timeout 5\u{0}"]),
            (.mongodb, ["security:\n  authorization: disabled", "net:\n  bindIp: 0.0.0.0", "storage:\n  dbPath: /tmp/store",
                        "storage:\n  wiredTiger:\n    engineConfig:\n      cacheSizeGB: 0.1", "storage:", "storage: {dbPath: /tmp}"])
        ]
        for (kind, invalid) in invalidConfigurations {
            let file = config(kind)
            let original = try file.load()
            for text in invalid {
                XCTAssertThrowsError(try file.replace(text, expecting: original), "\(kind) \(text)")
            }
            XCTAssertEqual(try file.load(), original)
        }
    }

    func testManualChangesAreValidatedAtStartupAndCanBeRepaired() throws {
        let file = config(.redis)
        _ = try file.load()
        try Data("bind 0.0.0.0\n".utf8).write(to: file.file)
        XCTAssertThrowsError(try file.arguments(["--port", "32123"]))
        let original = try file.load()
        XCTAssertEqual(original, "bind 0.0.0.0\n")
        try file.replace("timeout 9\n", expecting: original)
        XCTAssertEqual(try file.arguments(["--port", "32123"]), [file.file.path, "--port", "32123"])
    }

    func testRejectSymlinksAndHardlinksToExternalFiles() throws {
        let file = config(.postgresql)
        let initial = try file.load()
        let external = root.appendingPathComponent("outside")
        try Data(initial.utf8).write(to: external)
        try fm.removeItem(at: file.file)
        try fm.createSymbolicLink(at: file.file, withDestinationURL: external)
        XCTAssertThrowsError(try file.load())
        XCTAssertThrowsError(try file.replace("max_connections=99", expecting: initial))
        try fm.removeItem(at: file.file)
        try fm.linkItem(at: external, to: file.file)
        XCTAssertThrowsError(try file.load())
        XCTAssertEqual(try String(contentsOf: external), initial)
        let linked = root.appendingPathComponent("other")
        try fm.createSymbolicLink(at: linked, withDestinationURL: file.file.deletingLastPathComponent())
        XCTAssertThrowsError(try DatabaseConfiguration(kind: .redis, runtime: linked).load())
    }
}
