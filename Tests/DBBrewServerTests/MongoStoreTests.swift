import Foundation
import XCTest
@testable import BrewCore
@testable import DBBrewServer

/// Uses only the Store's disposable data folder and a high loopback port.
final class MongoStoreTests: XCTestCase {
    @MainActor
    private func open(_ root: URL) -> Store {
        let store = Store(root: root)
        store.portState = .direct
        store.hostsWriter = { _ in XCTFail("A database change attempted to edit hosts") }
        return store
    }

    @MainActor
    private func idle(_ store: Store) async throws {
        while store.busy != nil { try await Task.sleep(nanoseconds: 30_000_000) }
        if let error = store.problem { throw Problem(error) }
    }

    private func anonymous(_ item: Instance, allowed: Bool) throws {
        let client = try MongoAdminConnection(port: item.port)
        do {
            try client.command(MongoBSON.string("usersInfo", "dbbrew-anonymous-check"))
            XCTAssertTrue(allowed, "Unexpected unauthenticated access")
        } catch let error as MongoAdminConnection.Rejected {
            XCTAssertFalse(allowed, "Anonymous access should be enabled")
            XCTAssertEqual(error.code, 13)
        }
    }

    @MainActor
    func testMongoProvisionRenameDisableReenableAndReopen() async throws {
        guard Brew.detect()?.installed("mongodb-community") != nil else { throw XCTSkip("No local Homebrew MongoDB") }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("DB Brew Mongo \(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let language: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        var store = open(root)
        defer {
            language.apply()
            if store.runner.active.isEmpty { try? fm.removeItem(at: root) }
        }
        guard let port = (0..<100).lazy.map({ _ in Int.random(in: 22000...48000) }).first(where: {
            (try? Loopback.check([$0])) != nil
        }) else { throw Problem("No free loopback port") }
        let data = root.appendingPathComponent("data")
        let item = Instance(engine: .mongodb, name: "Managed MongoDB", port: port, directory: data.path)
        let first = DatabaseLogin(mode: .account, username: "mongo_admin")
        let renamed = DatabaseLogin(mode: .account, username: "new-admin")
        let off = DatabaseLogin(mode: .disabled, username: renamed.username)
        let initial = DatabaseLogin.initial(.mongodb)
        let one = UUID().uuidString, two = UUID().uuidString, three = UUID().uuidString
        do {
            try store.save(Workspace(instances: [item]))
            XCTAssertEqual(try store.databaseProfile(item).login(), initial)
            try await store.saveDatabaseLogin(first, replacing: initial, password: one, for: item)
            XCTAssertEqual(try store.databaseProfile(item).login(), first)
            XCTAssertTrue(store.active.isEmpty)
            XCTAssertTrue(store.runner.active.isEmpty)
            XCTAssertFalse(Loopback.available(port))

            store.start(item)
            try await idle(store)
            XCTAssertTrue(store.active.contains(item.id))
            try anonymous(item, allowed: false)
            try await MongoAccount.verify(port: port, username: first.username, password: one)

            // A second workspace on the same port must not try to administer this server.
            let other = open(root.appendingPathComponent("other"))
            let otherItem = Instance(engine: .mongodb, name: "Idle", port: port,
                                     directory: root.appendingPathComponent("uninitialized").path)
            try other.save(Workspace(instances: [otherItem]))
            do {
                try await other.saveDatabaseLogin(first, replacing: initial, password: three, for: otherItem)
                XCTFail("Occupied port was accepted")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("127.0.0.1:" + String(port)))
            }
            XCTAssertTrue(other.runner.active.isEmpty)
            XCTAssertFalse(fm.fileExists(atPath: otherItem.directory))
            try await MongoAccount.verify(port: port, username: first.username, password: one)

            do {
                try await store.saveDatabaseLogin(renamed, replacing: first, password: two, currentPassword: three, for: item)
                XCTFail("Incorrect current password was accepted")
            } catch { XCTAssertFalse(error.localizedDescription.contains(three)) }
            XCTAssertTrue(store.active.contains(item.id))
            XCTAssertEqual(try store.databaseProfile(item).login(), first)
            try await MongoAccount.verify(port: port, username: first.username, password: one)

            try await store.saveDatabaseLogin(renamed, replacing: first, password: two, currentPassword: one, for: item)
            XCTAssertTrue(store.active.contains(item.id))
            XCTAssertEqual(try store.databaseProfile(item).login(), renamed)
            try await MongoAccount.verify(port: port, username: renamed.username, password: two)
            do {
                try await MongoAccount.verify(port: port, username: first.username, password: one)
                XCTFail("Old administrator was still active")
            } catch { XCTAssertFalse(error.localizedDescription.contains(one)) }
            do {
                try await store.saveDatabaseLogin(off, replacing: renamed, password: "", currentPassword: one, for: item)
                XCTFail("Disabled authentication without the current password")
            } catch { XCTAssertFalse(error.localizedDescription.contains(one)) }
            try anonymous(item, allowed: false)
            try await store.saveDatabaseLogin(off, replacing: renamed, password: "", currentPassword: two, for: item)
            XCTAssertEqual(try store.databaseProfile(item).login(), off)
            XCTAssertTrue(store.active.contains(item.id))
            try anonymous(item, allowed: true)
            try await store.saveDatabaseLogin(renamed, replacing: off, password: two, currentPassword: two, for: item)
            try anonymous(item, allowed: false)
            try await MongoAccount.verify(port: item.port, username: renamed.username, password: two)
            try await store.saveDatabaseLogin(off, replacing: renamed, password: "", currentPassword: two, for: item)
            try await store.saveDatabaseLogin(renamed, replacing: off, password: three, currentPassword: two, for: item)
            XCTAssertTrue(store.active.contains(item.id))
            try anonymous(item, allowed: false)
            try await MongoAccount.verify(port: port, username: renamed.username, password: three)
            do {
                try await MongoAccount.verify(port: port, username: renamed.username, password: two)
                XCTFail("The former password survived re-enabling authentication")
            } catch { XCTAssertFalse(error.localizedDescription.contains(two)) }

            try await store.shutdown()
            XCTAssertTrue(store.runner.active.isEmpty)
            store = open(root)
            XCTAssertEqual(store.workspace.services, [item])
            XCTAssertEqual(try store.databaseProfile(item).login(), renamed)
            store.start(item)
            try await idle(store)
            try anonymous(item, allowed: false)
            try await MongoAccount.verify(port: port, username: renamed.username, password: three)
            store.stop(item)
            try await idle(store)
            XCTAssertTrue(store.runner.active.isEmpty)
            XCTAssertFalse(Loopback.available(port))
            for file in [root.appendingPathComponent("workspace.json"), data.appendingPathComponent(".db-brew-database.json"),
                         store.log(item)] {
                let bytes = try Data(contentsOf: file)
                for password in [one, two, three] {
                    XCTAssertNil(bytes.range(of: Data(password.utf8)), "Plaintext secret in \(file.lastPathComponent)")
                }
            }
        } catch {
            let failed = store
            try await Task { @MainActor in
                while failed.busy != nil { try await Task.sleep(nanoseconds: 30_000_000) }
                try await failed.shutdown()
            }.value
            throw error
        }
    }
}
