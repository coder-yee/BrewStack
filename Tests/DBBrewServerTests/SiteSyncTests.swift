import XCTest
import BrewCore
@testable import DBBrewServer

final class SiteSyncTests: XCTestCase {
    @MainActor
    private func store() -> Store {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = Store(root: root, detectBrew: { nil })
        store.hostsWriter = { _ in XCTFail("Unexpected hosts write") }
        return store
    }

    @MainActor
    func testGrantAndChangingDomainsSyncOnlyTheSavedSet() async throws {
        let store = store()
        var writes: [[String]] = []
        store.hostsWriter = { sites in writes.append(sites.map(\.host)) }
        var web = store.workspace.make(.nginx, root: store.root)
        web.sites = [Site(host: "localhost.php", root: store.root.path, php: "php@8.5.12")]
        store.portState = .pending
        try store.save(store.workspace.replacing(web))
        XCTAssertNil(store.hostsJob)
        XCTAssertTrue(writes.isEmpty)
        store.syncHostsFromMenu()
        XCTAssertTrue(store.showPortPrompt)
        store.portState = .granted
        try await store.syncConfiguredHosts()
        XCTAssertEqual(writes, [["localhost.php"]])
        web.name = "Changed"
        try store.save(store.workspace.replacing(web))
        XCTAssertNil(store.hostsJob)
        web.sites[0].host = "new.test"
        try store.save(store.workspace.replacing(web))
        XCTAssertNil(store.busy)
        await store.hostsJob?.value
        store.remove(web)
        await store.hostsJob?.value
        XCTAssertEqual(writes, [["localhost.php"], ["new.test"], []])
    }

    @MainActor
    func testLatestSavedNamesWinAndFailedSavesNeverWrite() async throws {
        let store = store()
        store.portState = .granted
        var writes: [[String]] = []
        store.hostsWriter = { writes.append($0.map(\.host)) }
        var web = store.workspace.make(.nginx, root: store.root)
        web.sites = [Site(host: "old.test", root: store.root.path, php: "")]
        try store.save(store.workspace.replacing(web))
        web.sites[0].host = "localhost.php"
        try store.save(store.workspace.replacing(web))
        web.port = -1
        XCTAssertThrowsError(try store.save(store.workspace.replacing(web)))
        await store.hostsJob?.value
        XCTAssertEqual(writes, [["localhost.php"]])
        XCTAssertNil(store.problem)
    }

    @MainActor
    func testManualSyncNeedsNoHomebrewAndAnUnreadableWorkspaceCannotClearHosts() async throws {
        let store = store()
        var writes = 0
        store.portState = .granted
        store.hostsWriter = { _ in writes += 1 }
        try await store.syncConfiguredHosts()
        XCTAssertEqual(writes, 0)
        try store.save(Workspace())
        store.syncHostsFromMenu()
        while store.busy != nil { await Task.yield() }
        XCTAssertEqual(writes, 1)
        try Data("invalid".utf8).write(to: store.root.appendingPathComponent("workspace.json"))
        let broken = Store(root: store.root, detectBrew: { nil })
        broken.portState = .granted
        broken.hostsWriter = { _ in XCTFail("Corrupt data must never remove other mappings") }
        broken.scheduleHostsSync()
        XCTAssertNil(broken.hostsJob)
        do { try await broken.syncConfiguredHosts(); XCTFail("Expected a load error") } catch {}
    }
}
