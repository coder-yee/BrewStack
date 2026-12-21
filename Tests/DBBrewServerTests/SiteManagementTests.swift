import Foundation
import XCTest
import SwiftUI
@testable import BrewCore
@testable import DBBrewServer

final class SiteManagementTests: XCTestCase {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("dbbrew-site-edit-\(UUID())", isDirectory: true)

    private func port() throws -> Int {
        for _ in 0..<100 {
            let port = Int.random(in: 20_000...48_000)
            if (try? Loopback.check([port])) != nil { return port }
        }
        throw Problem("No local test port")
    }

    @MainActor
    private func exercise(live: Bool, _ work: @MainActor (Store, Instance, URL) async throws -> Void) async throws {
        if live, Brew.detect()?.installed("nginx") == nil { throw XCTSkip("Requires Homebrew Nginx") }
        let language: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        defer { language.apply() }
        let store = Store(root: root.appendingPathComponent("workspace"), detectBrew: { live ? Brew.detect() : nil })
        defer { if store.runner.active.isEmpty { try? fm.removeItem(at: root) } }
        store.hostsWriter = { _ in XCTFail("Tests must not edit the system hosts file") }
        store.portState = .direct
        var web = Instance(engine: .nginx, name: "First service", port: try port())
        let first = root.appendingPathComponent("原 项目")
        let second = root.appendingPathComponent("sibling")
        let third = root.appendingPathComponent("新 项目")
        let alias = root.appendingPathComponent("alias")
        for folder in [first, second, third] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        web.sites = [Site(host: "first.test", root: first.path, php: "", isEnabled: live),
                     Site(host: "second.test", root: second.path, php: "")]
        let contents = [first.appendingPathComponent("index.html"): "first",
                        first.appendingPathComponent(".env"): UUID().uuidString,
                        first.appendingPathComponent("index.php"): "<?php echo PHP_SAPI;",
                        second.appendingPathComponent("index.html"): "sibling",
                        third.appendingPathComponent("entry.html"): "edited",
                        third.appendingPathComponent(".keep"): UUID().uuidString]
        for (url, value) in contents { try Data(value.utf8).write(to: url) }
        try fm.createSymbolicLink(at: alias, withDestinationURL: third)
        let link = first.appendingPathComponent("linked")
        try fm.createSymbolicLink(at: link, withDestinationURL: second)
        try store.save(Workspace(instances: [web]))
        do {
            try await work(store, web, alias)
            try await store.shutdown()
        } catch {
            try await Task { @MainActor in
                while store.busy != nil { try await Task.sleep(nanoseconds: 25_000_000) }
                try await store.shutdown()
            }.value
            throw error
        }
        XCTAssertTrue(store.runner.active.isEmpty)
        for (url, value) in contents { XCTAssertEqual(try Data(contentsOf: url), Data(value.utf8)) }
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: alias.path), third.path)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), second.path)
    }

    @MainActor
    private func rejected(_ work: @MainActor () async throws -> Void) async {
        do { try await work(); XCTFail("The site operation should have been rejected") }
        catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }

    @MainActor
    func testOfflineEditRejectsStaleDraftsAndRemovePreservesFilesAndOtherServices() async throws {
        try await exercise(live: false) { store, web, alias in
            let original = web.sites[0]
            var other = store.workspace.make(.nginx, root: store.root)
            other.sites = [Site(host: original.host, root: original.root, php: "")]
            try store.save(store.workspace.replacing(other))
            var mappings = [Set<String>]()
            store.hostsWriter = { mappings.append(Set($0.map(\.host))) }
            store.portState = .granted

            var draft = original
            draft.host = "edited.test"
            draft.root = alias.path
            draft.https = true
            draft.indexFiles = "entry.html"
            draft.rewriteRules = "try_files $uri /entry.html;"
            try await store.saveSite(draft, replacing: original, in: web.id)
            await store.hostsJob?.value
            var expected = web
            expected.sites[0] = draft
            XCTAssertEqual(store.workspace.instances, [expected, other])
            XCTAssertFalse(store.workspace.instances[0].sites[0].isEnabled)
            XCTAssertEqual(mappings.last, Set(["first.test", "second.test", "edited.test"]))
            XCTAssertEqual(try Workspace.load(from: store.root), store.workspace)
            var conflict = draft
            conflict.host = "second.test"
            await rejected { try await store.saveSite(conflict, replacing: draft, in: web.id) }
            await rejected { try await store.saveSite(original, replacing: original, in: web.id) }
            await rejected { try await store.removeSite(original, in: web.id) }
            await rejected { try await store.removeSite(draft, in: other.id) }
            XCTAssertEqual(store.workspace.instances, [expected, other])
            XCTAssertEqual(try Workspace.load(from: store.root), store.workspace)

            try await store.removeSite(draft, in: web.id)
            await store.hostsJob?.value
            expected.sites.removeFirst()
            XCTAssertEqual(store.workspace.instances, [expected, other])
            XCTAssertEqual(mappings.last, Set(["first.test", "second.test"]))
            try await store.removeSite(web.sites[1], in: web.id)
            await store.hostsJob?.value
            expected.sites.removeAll()
            XCTAssertEqual(mappings.last, Set(["first.test"]))
            XCTAssertTrue(store.runner.active.isEmpty)
            let reopened = Store(root: store.root, detectBrew: { nil })
            XCTAssertEqual(reopened.workspace.instances, [expected, other])
            XCTAssertNil(reopened.problem)
        }
    }

    @MainActor
    func testOfflineEditPreservesLegacyPHPReferenceAndCanRemoveMissingProject() async throws {
        try await exercise(live: false) { store, web, _ in
            var php = Instance(engine: .php, name: "Legacy PHP", port: 9000)
            php.formula = "php@8.4"
            var saved = web
            saved.sites[0].php = php.key
            saved.sites[1].root = root.appendingPathComponent("offline-volume").path
            try store.save(Workspace(instances: [php, saved]))
            let shown = try XCTUnwrap(store.workspace.services.first?.sites.first)
            XCTAssertEqual(shown.php, php.formula)
            var draft = shown
            draft.host = "  ALIAS.test "
            draft.isEnabled = true
            try await store.saveSite(draft, replacing: shown, in: web.id)
            saved.sites[0].host = "alias.test"
            XCTAssertEqual(try Workspace.load(from: store.root).instances, [php, saved])
            try await store.removeSite(saved.sites[1], in: web.id)
            saved.sites.removeLast()
            XCTAssertEqual(try Workspace.load(from: store.root).instances, [php, saved])
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("offline-volume").path))
        }
    }

    @MainActor
    private func start(_ web: Instance, in store: Store) async throws {
        store.start(web)
        while store.busy != nil { try await Task.sleep(nanoseconds: 25_000_000) }
        if let problem = store.problem { throw Problem(problem) }
        XCTAssertTrue(store.active.contains(web.id))
    }

    // Keep the real URL and Host header, redirecting only the connection to
    // our private loopback listener. No system hosts changes or proxy.
    private func check(_ web: Instance, host: String, path: String = "/", body: String?) throws {
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        curl.arguments = ["-q", "--silent", "--noproxy", "*", "--max-time", "3",
                          "--connect-to", "\(host):80:127.0.0.1:\(web.port)",
                          "--write-out", "%{http_code}", "http://\(host)\(path)"]
        let output = Pipe()
        curl.standardOutput = output
        try curl.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        curl.waitUntilExit()
        XCTAssertEqual(curl.terminationStatus, 0)
        XCTAssertEqual(String(decoding: bytes.suffix(3), as: UTF8.self), body == nil ? "404" : "200", host)
        if let body { XCTAssertEqual(String(decoding: bytes.dropLast(3), as: UTF8.self), body, host) }
    }

    @MainActor
    func testCreateAndServeLocalhostAndHelloOnOneListener() async throws {
        try await exercise(live: true) { store, web, _ in
            var empty = web
            empty.sites = []
            try store.save(store.workspace.replacing(empty))
            try await store.addSite(Site(host: " LocalHost ", root: web.sites[0].root, php: ""), in: web.id)
            try await store.addSite(Site(host: "hello", root: web.sites[1].root, php: ""), in: web.id)
            let saved = try XCTUnwrap(Workspace.load(from: store.root).services.first)
            XCTAssertEqual(saved.sites.map(\.host), ["localhost", "hello"])
            try await start(saved, in: store)
            try check(saved, host: "localhost", body: "first")
            try check(saved, host: "hello", body: "sibling")
            try check(saved, host: "unknown", body: nil)
        }
    }

    @MainActor
    func testLiveEditAndRemoveChangeOnlySelectedRoutesAndPersistEmptyService() async throws {
        try await exercise(live: true) { store, web, alias in
            try await start(web, in: store)
            let pid = store.runtime(web).appendingPathComponent("nginx.pid")
            let master = try Data(contentsOf: pid)
            let original = web.sites[0]
            let sibling = web.sites[1]
            var mappings = [Set<String>]()
            store.hostsWriter = { mappings.append(Set($0.map(\.host))) }
            store.portState = .granted
            var draft = original
            draft.root = alias.path
            draft.host = "edited.test"
            draft.indexFiles = "entry.html"
            draft.rewriteRules = "try_files $uri /entry.html;"
            try await store.saveSite(draft, replacing: original, in: web.id)
            await store.hostsJob?.value
            XCTAssertEqual(mappings.last, Set([draft.host, sibling.host]))
            try check(web, host: draft.host, body: "edited")
            try check(web, host: draft.host, path: "/rewritten", body: "edited")
            try check(web, host: original.host, body: nil)
            try check(web, host: sibling.host, body: "sibling")

            var invalid = draft
            invalid.root = root.appendingPathComponent("missing").path
            await rejected { try await store.saveSite(invalid, replacing: draft, in: web.id) }
            XCTAssertEqual(try Workspace.load(from: store.root).services.first?.sites, [draft, sibling])
            try check(web, host: draft.host, body: "edited")
            try await store.removeSite(draft, in: web.id)
            await store.hostsJob?.value
            XCTAssertEqual(mappings.last, Set([sibling.host]))
            try check(web, host: draft.host, body: nil)
            try check(web, host: sibling.host, body: "sibling")
            try await store.removeSite(sibling, in: web.id)
            await store.hostsJob?.value
            XCTAssertEqual(mappings.last, Set<String>())
            XCTAssertEqual(try Data(contentsOf: pid), master)
            try check(web, host: sibling.host, body: nil)
            var empty = web
            empty.sites = []
            XCTAssertEqual(try Workspace.load(from: store.root).services, [empty])
            XCTAssertEqual(store.workspace.services, [empty])
            let replacement = Site(host: "again.test", root: original.root, php: "")
            try await store.addSite(replacement, in: web.id)
            await store.hostsJob?.value
            XCTAssertEqual(mappings.last, Set([replacement.host]))
            try check(web, host: replacement.host, body: "first")
            XCTAssertEqual(try Data(contentsOf: pid), master)
            XCTAssertEqual(try Workspace.load(from: store.root).services.first?.sites, [replacement])
        }
    }

    @MainActor
    func testEditingStaticToPHPAndRemovingItReleasesOnlyItsWorker() async throws {
        try await exercise(live: true) { store, web, _ in
            guard let php = store.installedPHP.first else { throw XCTSkip("Requires Homebrew PHP") }
            try await start(web, in: store)
            var draft = web.sites[0]
            draft.php = php.formula
            draft.indexFiles = "index.php"
            try await store.saveSite(draft, replacing: web.sites[0], in: web.id)
            try check(web, host: draft.host, body: "fpm-fcgi")
            XCTAssertEqual(store.workers.ownedPorts(by: web.id).count, 1)
            try await store.removeSite(draft, in: web.id)
            XCTAssertEqual(store.runner.active, [web.id])
            XCTAssertTrue(store.workers.ownedPorts(by: web.id).isEmpty)
            try check(web, host: draft.host, body: nil)
            try check(web, host: web.sites[1].host, body: "sibling")
        }
    }

    @MainActor
    func testDisabledSiteCanAddAndReleaseTLSListenerWithoutChangingOtherRoutes() async throws {
        try await exercise(live: true) { store, original, _ in
            var web = original
            repeat { web.tlsPort = try port() } while web.tlsPort == web.port
            web.sites[0].isEnabled = false
            try store.save(store.workspace.replacing(web))
            try await start(web, in: store)
            let master = store.runtime(web).appendingPathComponent("nginx.pid")
            let pid = try Data(contentsOf: master)
            XCTAssertFalse(Loopback.available(web.tlsPort))
            var draft = web.sites[0]
            draft.https = true
            try await store.saveSite(draft, replacing: web.sites[0], in: web.id)
            XCTAssertTrue(Loopback.available(web.tlsPort))
            XCTAssertFalse(store.workspace.instances[0].sites[0].isEnabled)
            try check(web, host: draft.host, body: nil)
            try check(web, host: web.sites[1].host, body: "sibling")
            try await store.removeSite(draft, in: web.id)
            for _ in 0..<50 {
                if !Loopback.available(web.tlsPort) { break }
                try await Task.sleep(nanoseconds: 40_000_000)
            }
            XCTAssertFalse(Loopback.available(web.tlsPort))
            XCTAssertEqual(try Data(contentsOf: master), pid)
            try check(web, host: web.sites[1].host, body: "sibling")
        }
    }

    @MainActor
    func testFailedWorkspaceWriteRestoresRemovedRouteAndProject() async throws {
        try await exercise(live: true) { store, web, _ in
            try await start(web, in: store)
            let file = store.root.appendingPathComponent("workspace.json")
            let backup = store.root.appendingPathComponent("test-original.json")
            try fm.moveItem(at: file, to: backup)
            try fm.createDirectory(at: file, withIntermediateDirectories: false)
            try Data().write(to: file.appendingPathComponent("prevent-replacement"))
            await rejected { try await store.removeSite(web.sites[0], in: web.id) }
            XCTAssertEqual(store.workspace.services, [web])
            XCTAssertTrue(store.active.contains(web.id))
            try check(web, host: web.sites[0].host, body: "first")
            try check(web, host: web.sites[1].host, body: "sibling")
        }
    }

    @MainActor
    func testSingleSiteSheetSavesSelectedSecondRowWithoutStartingNginx() async throws {
        _ = NSApplication.shared
        try await exercise(live: false) { store, web, _ in
            let target = SiteEditor.Target(service: web, site: web.sites[1])
            let host = NSHostingView(rootView: SiteEditor(store: store, target: target))
            let panel = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
            panel.alphaValue = 0
            panel.contentView = host
            panel.orderFront(nil)
            defer { panel.orderOut(nil) }
            try await Task.sleep(nanoseconds: 120_000_000)
            @MainActor func editor(_ view: NSView) -> NSTextView? {
                if let input = view as? NSTextView, !input.isFieldEditor { return input }
                return view.subviews.lazy.compactMap { editor($0) }.first
            }
            let rules = try XCTUnwrap(editor(host))
            let newRules = "try_files $uri /index.html;"
            rules.string = newRules
            rules.didChangeText()
            try await Task.sleep(nanoseconds: 100_000_000)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let click = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 504, y: 31),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                panel.sendEvent(click)
            }
            for _ in 0..<50 {
                if store.workspace.instances[0].sites[1].rewriteRules == newRules { break }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            var expected = web
            expected.sites[1].rewriteRules = newRules
            XCTAssertEqual(try Workspace.load(from: store.root).instances, [expected])
            XCTAssertTrue(store.runner.active.isEmpty)
        }
    }

    func testReloadProbeDistinguishesEditsWithUnchangedSiteID() {
        let site = Site(host: "first.test", root: "/tmp/path", php: "")
        let initial = Web.siteRevision([site])
        for edit in [\Site.root, \Site.host, \Site.php, \Site.indexFiles, \Site.rewriteRules] {
            var changed = site
            changed[keyPath: edit] += "different"
            XCTAssertNotEqual(initial, Web.siteRevision([changed]))
        }
    }
}
