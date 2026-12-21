import Foundation
import XCTest
@testable import BrewCore

final class MongoAccountTests: XCTestCase {
    private typealias B = MongoBSON

    func testTruncatedDuplicateAndMalformedAdminRepliesAreRejected() throws {
        let ok = B.number("ok")
        for bytes in [Data(), B.document(ok + ok), Data(B.document(ok).dropLast()),
                      B.document(Data([5, 65, 0]) + B.int(-1) + Data([0]))] {
            var reader = B.Reader(data: bytes)
            XCTAssertThrowsError(try reader.read())
        }
    }

    func testInvalidInputsNeverIncludeSecretsInErrors() async throws {
        for (user, password) in [("invalid:name", UUID().uuidString), ("admin", ""),
                                 ("admin", "hidden\ntext"), ("user", String(repeating: "密", count: 43))] {
            do {
                try await MongoAccount.change(port: 0, currentUser: nil, currentPassword: "",
                                              username: user, password: password)
                XCTFail("Accepted invalid account data")
            } catch {
                XCTAssertFalse(error.localizedDescription.isEmpty)
                if !password.isEmpty { XCTAssertFalse(error.localizedDescription.contains(password)) }
            }
        }
    }

    func testProvisionResetRenameAndOldCredentialsAreRejected() async throws {
        let original = "旧密码' ; " + UUID().uuidString
        let second = "Ⅱ~# " + UUID().uuidString
        let final = UUID().uuidString
        try await withTemporaryServer(auth: true) { port, log in
            let first = "local_admin", next = "new-admin"
            try await MongoAccount.change(port: port, currentUser: nil, currentPassword: "",
                                          username: first, password: original)
            try await MongoAccount.verify(port: port, username: first, password: original)
            XCTAssertThrowsError(try MongoAdminConnection(port: port).command(B.string("usersInfo", first)))

            // The localhost exception must not allow a second administrator.
            do {
                try await MongoAccount.change(port: port, currentUser: nil, currentPassword: "",
                                              username: next, password: final)
                XCTFail("Created another account without authenticating")
            } catch { XCTAssertFalse(error.localizedDescription.contains(final)) }
            do {
                try await MongoAccount.change(port: port, currentUser: first, currentPassword: second,
                                              username: first, password: final)
                XCTFail("Changed password with invalid credentials")
            } catch { XCTAssertFalse(error.localizedDescription.contains(second)) }
            try await MongoAccount.verify(port: port, username: first, password: original)
            try await MongoAccount.change(port: port, currentUser: first, currentPassword: original,
                                          username: first, password: second)
            try await assertRejected(port, first, original)
            try await MongoAccount.verify(port: port, username: first, password: second)
            try await MongoAccount.change(port: port, currentUser: first, currentPassword: second,
                                          username: next, password: final)
            try await assertRejected(port, first, second)
            try await MongoAccount.verify(port: port, username: next, password: final)
            let output = try String(contentsOf: log)
            for password in [original, second, final] { XCTAssertFalse(output.contains(password)) }
        }
    }

    func testRefusesProvisioningOnAnOpenServer() async throws {
        try await withTemporaryServer(auth: false) { port, _ in
            do {
                try await MongoAccount.change(port: port, currentUser: nil, currentPassword: "",
                                              username: "local_admin", password: UUID().uuidString)
                XCTFail("Created an administrator without access control")
            } catch { XCTAssertTrue(error is Problem) }
            let result = try MongoAdminConnection(port: port).command(B.string("usersInfo", "local_admin"))
            guard case .object(let users) = result["users"] else { return XCTFail("Missing users") }
            XCTAssertTrue(users.isEmpty)
        }
    }

    private func assertRejected(_ port: Int, _ user: String, _ password: String) async throws {
        do {
            try await MongoAccount.verify(port: port, username: user, password: password)
            XCTFail("The previous credentials still work")
        } catch { XCTAssertFalse(error.localizedDescription.contains(password)) }
    }

    private func withTemporaryServer(auth: Bool, run: (Int, URL) async throws -> Void) async throws {
        guard let prefix = Brew.detect()?.installed("mongodb-community") else {
            throw XCTSkip("No local Homebrew MongoDB")
        }
        guard let port = (0..<120).lazy.map({ _ in Int.random(in: 24000...48000) }).first(where: {
            (try? Loopback.check([$0])) != nil
        }) else { throw Problem("No free loopback port") }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dbbrew-mongo-\(UUID())")
        let data = root.appendingPathComponent("db")
        let log = root.appendingPathComponent("test.log")
        try fm.createDirectory(at: data, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let process = Process()
        defer {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
            try? fm.removeItem(at: root)
        }
        process.executableURL = prefix.appendingPathComponent("bin/mongod")
        process.arguments = ["--bind_ip", "127.0.0.1", "--dbpath", data.path, "--port", String(port),
                             "--nounixsocket", "--wiredTigerCacheSizeGB", "0.3",
                             "--logpath", log.path] + (auth ? ["--auth"] : [])
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while process.isRunning && ContinuousClock.now < deadline {
            // Make sure this exact temporary process bound the chosen port.
            if (try? String(contentsOf: log).contains("Waiting for connections")) == true,
               process.isRunning, Loopback.available(port) {
                try await run(port, log)
                return
            }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        throw Problem("Temporary MongoDB failed to start.")
    }
}
