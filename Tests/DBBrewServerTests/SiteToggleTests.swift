import Foundation
import XCTest
import BrewCore
@testable import DBBrewServer

final class SiteToggleTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("dbbrew-sites-\(UUID().uuidString)", isDirectory: true)
    private let fm = FileManager.default

    private func port(excluding reserved: Int = 0) throws -> Int {
        for _ in 0..<100 {
            let value = Int.random(in: 20_000...48_000)
            if value != reserved, (try? Loopback.check([value])) != nil { return value }
        }
        throw Problem("No available test port")
    }

    @MainActor
    private func openStore() -> Store {
        let store = Store(root: root)
        store.hostsWriter = { _ in } // Requests use explicit Host headers, never the system resolver.
        store.portState = .direct
        return store
    }

    @MainActor
    private func idle(_ store: Store, expectFailure: Bool = false) async throws {
        while store.busy != nil { try await Task.sleep(nanoseconds: 25_000_000) }
        XCTAssertFalse(store.showPortPrompt)
        if expectFailure {
            XCTAssertNotNil(store.problem)
            store.problem = nil
        } else if let problem = store.problem {
            throw Problem(problem)
        }
    }

    @MainActor
    private func exercise(_ run: @MainActor (Store, Instance) async throws -> Void) async throws {
        guard Brew.detect()?.installed("nginx") != nil else { throw XCTSkip("No Homebrew Nginx") }
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let language: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        defer { language.apply() }
        let store = openStore()
        defer { if store.runner.active.isEmpty { try? fm.removeItem(at: root) } }
        var service = Instance(engine: .nginx, name: "Toggle test", port: try port())
        service.tlsPort = try port(excluding: service.port)
        for host in ["first.test", "second.test"] {
            let dir = root.appendingPathComponent(host)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            let site = Site(host: host, root: dir.path, php: "")
            try Data(site.id.uuidString.utf8).write(to: dir.appendingPathComponent("index.html"))
            service.sites.append(site)
        }
        try store.save(Workspace(instances: [service]))
        do {
            try await run(store, service)
            try await store.shutdown()
            XCTAssertTrue(store.runner.active.isEmpty)
        } catch {
            // Limit cleanup to processes owned by this temporary Store.
            try await Task { @MainActor in
                while store.busy != nil { try await Task.sleep(nanoseconds: 25_000_000) }
                try await store.shutdown()
            }.value
            throw error
        }
    }

    @MainActor
    private func saved(_ store: Store, _ flags: [Bool]) throws -> Instance {
        let service = try XCTUnwrap(store.workspace.services.first)
        XCTAssertEqual(service.sites.map(\.isEnabled), flags)
        XCTAssertEqual(try Workspace.load(from: root).services, [service])
        return service
    }

    @MainActor
    private func pid(_ store: Store, _ service: Instance) throws -> Int {
        XCTAssertTrue(store.active.contains(service.id))
        let path = store.runtime(service).appendingPathComponent("nginx.pid")
        let text = try String(contentsOf: path).trimmingCharacters(in: .whitespacesAndNewlines)
        return try XCTUnwrap(Int(text))
    }

    private func response(_ service: Instance, _ site: Site) throws -> (String, String) {
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        curl.arguments = ["-q", "--silent", "--noproxy", "*", "--max-time", "2",
                          "--header", "Host: " + site.host, "--write-out", "%{http_code}",
                          "http://127.0.0.1:\(service.port)/"]
        let output = Pipe()
        curl.standardOutput = output
        try curl.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        curl.waitUntilExit()
        guard curl.terminationStatus == 0 else { throw Problem("curl failed for \(site.host)") }
        return (String(decoding: bytes.suffix(3), as: UTF8.self), String(decoding: bytes.dropLast(3), as: UTF8.self))
    }

    private func checkResponses(_ service: Instance) async throws {
        // A graceful Nginx reload may complete just after the control command returns.
        for site in service.sites {
            let expected = site.id.uuidString + (site.php.isEmpty ? "" : "|fpm-fcgi")
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while true {
                let (status, body) = try response(service, site)
                let matches = site.isEnabled
                    ? status == "200" && body == expected
                    : status == "404" && !body.contains(site.id.uuidString)
                if matches { break }
                guard ContinuousClock.now < deadline else {
                    throw Problem("\(site.host) enabled=\(site.isEnabled) returned \(status), \(body.prefix(100))")
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    func testLegacySiteIsEnabledByDefault() throws {
        let site = Site(host: "legacy.test", root: root.path, php: "")
        XCTAssertTrue(site.isEnabled)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(site)) as? [String: Any])
        json.removeValue(forKey: "isEnabled")
        let old = try JSONDecoder().decode(Site.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(old.isEnabled)
    }

    @MainActor
    func testSiteButtonStartsStoppedServiceAndPreservesOtherChoices() async throws {
        try await exercise { store, web in
            let first = web.sites[0].id, second = web.sites[1].id
            store.setSiteEnabled(false, siteID: first, in: web.id)
            store.setSiteEnabled(false, siteID: second, in: web.id)
            XCTAssertTrue(store.active.isEmpty)
            store.toggleSite(first, in: web.id)
            try await idle(store)
            try await checkResponses(saved(store, [true, false]))
            let master = try pid(store, web)
            store.toggleSite(second, in: web.id)
            try await idle(store)
            try await checkResponses(saved(store, [true, true]))
            store.toggleSite(first, in: web.id)
            try await idle(store)
            try await checkResponses(saved(store, [false, true]))
            XCTAssertEqual(try pid(store, web), master)
            store.stop(web)
            try await idle(store)
            store.toggleSite(second, in: web.id)
            try await idle(store)
            try await checkResponses(saved(store, [false, true]))
        }
    }

    @MainActor
    func testSiteButtonDoesNotEnableInvalidProjectAfterFailedLaunch() async throws {
        try await exercise { store, web in
            var edited = web
            edited.sites[0].root = root.appendingPathComponent("missing").path
            edited.sites[0].isEnabled = false
            try store.save(store.workspace.replacing(edited))
            store.toggleSite(edited.sites[0].id, in: web.id)
            try await idle(store, expectFailure: true)
            XCTAssertTrue(store.runner.active.isEmpty)
            _ = try saved(store, [false, true])
        }
    }

    @MainActor
    func testLiveSiteTogglesKeepMasterAndOtherDomainAvailable() async throws {
        try await exercise { store, service in
            store.start(service)
            try await idle(store)
            let master = try pid(store, service)
            try await checkResponses(saved(store, [true, true]))
            for (index, flags) in [(0, [false, true]), (1, [false, false]), (0, [true, false]), (1, [true, true])] {
                store.setSiteEnabled(flags[index], siteID: service.sites[index].id, in: service.id)
                try await idle(store)
                try await checkResponses(saved(store, flags))
                XCTAssertEqual(try pid(store, service), master)
            }
        }
    }

    @MainActor
    func testSharedPHPIsReleasedOnlyAfterLastSiteStopsAndReacquiredOnEnable() async throws {
        try await exercise { store, service in
            guard let php = store.installedPHP.first else { throw XCTSkip("No Homebrew PHP") }
            var web = service
            for i in web.sites.indices {
                web.sites[i].php = php.formula
                web.sites[i].indexFiles = "index.php index.html"
                let site = web.sites[i]
                let script = "<?php echo '\(site.id.uuidString)|', PHP_SAPI;"
                try Data(script.utf8).write(to: URL(fileURLWithPath: site.root).appendingPathComponent("index.php"))
            }
            let unused = root.appendingPathComponent("unused.test")
            try fm.createDirectory(at: unused, withIntermediateDirectories: false)
            var disabled = Site(host: "unused.test", root: unused.path, php: "php@8.999.999")
            disabled.isEnabled = false
            web.sites.append(disabled)
            try store.save(store.workspace.replacing(web))
            XCTAssertNil(store.brew?.installed(disabled.php))
            XCTAssertNil(store.missing(for: web))

            store.start(web)
            try await idle(store)
            let master = try pid(store, web)
            try await checkResponses(saved(store, [true, true, false]))
            let shared = store.runner.active.subtracting([web.id])
            XCTAssertEqual(shared.count, 1)

            store.setSiteEnabled(false, siteID: web.sites[0].id, in: web.id)
            try await idle(store)
            try await checkResponses(saved(store, [false, true, false]))
            XCTAssertEqual(store.runner.active.subtracting([web.id]), shared)

            store.setSiteEnabled(false, siteID: web.sites[1].id, in: web.id)
            try await idle(store)
            try await checkResponses(saved(store, [false, false, false]))
            XCTAssertEqual(store.runner.active, [web.id])

            store.setSiteEnabled(true, siteID: web.sites[0].id, in: web.id)
            try await idle(store)
            try await checkResponses(saved(store, [true, false, false]))
            XCTAssertEqual(store.runner.active.subtracting([web.id]).count, 1)
            XCTAssertEqual(try pid(store, web), master)
        }
    }

    @MainActor
    func testOfflineChoiceSurvivesStartStopRestartAndReopen() async throws {
        try await exercise { store, service in
            store.setSiteEnabled(false, siteID: service.sites[0].id, in: service.id)
            try await idle(store)
            XCTAssertTrue(store.runner.active.isEmpty)
            XCTAssertFalse(Loopback.available(service.port))
            let flags = [false, true]
            _ = try saved(store, flags)
            // Actions may come from menus that captured the old row.
            store.start(service)
            try await idle(store)
            try await checkResponses(saved(store, flags))
            store.restart(service)
            try await idle(store)
            try await checkResponses(saved(store, flags))
            store.stop(service)
            try await idle(store)
            XCTAssertTrue(store.runner.active.isEmpty)
            store.start(try saved(store, flags))
            try await idle(store)
            try await checkResponses(saved(store, flags))
            try await store.shutdown()
            let reopened = openStore()
            XCTAssertTrue(reopened.runner.active.isEmpty)
            do {
                reopened.start(try saved(reopened, flags))
                try await idle(reopened)
                try await checkResponses(saved(reopened, flags))
                try await reopened.shutdown()
            } catch {
                try? await reopened.shutdown()
                throw error
            }
        }
    }

    @MainActor
    func testLiveChoiceSurvivesStoppingNginxEvenWhenEverySiteIsOff() async throws {
        try await exercise { store, service in
            store.start(service)
            try await idle(store)
            for (index, flags) in [(0, [false, true]), (1, [false, false]), (0, [true, false])] {
                store.setSiteEnabled(flags[index], siteID: service.sites[index].id, in: service.id)
                try await idle(store)
                store.stop(service)
                try await idle(store)
                XCTAssertTrue(store.runner.active.isEmpty)
                _ = try saved(store, flags)
                store.start(service)
                try await idle(store)
                try await checkResponses(saved(store, flags))
            }
        }
    }

    @MainActor
    func testFailedSaveRollsBackLiveReloadWithoutStoppingOtherSites() async throws {
        try await exercise { store, service in
            store.start(service)
            try await idle(store)
            let master = try pid(store, service)
            let file = root.appendingPathComponent("workspace.json")
            let original = root.appendingPathComponent("saved-workspace.json")
            try fm.moveItem(at: file, to: original)
            try fm.createDirectory(at: file, withIntermediateDirectories: false)
            try Data().write(to: file.appendingPathComponent("block-replacement"))
            store.setSiteEnabled(false, siteID: service.sites[0].id, in: service.id)
            try await idle(store, expectFailure: true)
            try fm.removeItem(at: file)
            try fm.moveItem(at: original, to: file)
            try await checkResponses(saved(store, [true, true]))
            XCTAssertEqual(try pid(store, service), master)
        }
    }

    @MainActor
    func testFailedEnablePreservesRunningSiteAndSavedChoice() async throws {
        try await exercise { store, service in
            store.start(service)
            try await idle(store)
            let master = try pid(store, service)
            let first = service.sites[0]
            store.setSiteEnabled(false, siteID: first.id, in: service.id)
            try await idle(store)
            let previous = try saved(store, [false, true])
            try await checkResponses(previous)
            let offline = root.appendingPathComponent("temporarily-offline")
            try fm.moveItem(at: URL(fileURLWithPath: first.root), to: offline)
            store.setSiteEnabled(true, siteID: first.id, in: service.id)
            try await idle(store, expectFailure: true)
            XCTAssertEqual(try saved(store, [false, true]), previous)
            XCTAssertEqual(try pid(store, service), master)
            try await checkResponses(previous)
        }
    }
}
