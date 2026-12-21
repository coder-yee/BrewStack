import BrewCore
import SwiftUI
import XCTest
@testable import DBBrewServer

final class WindowLifetimeTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("dbbrew-lifetime-\(UUID())", isDirectory: true)

    @MainActor
    func testDockTracksWorkspaceCloseAndReopenOnly() async throws {
        let app = NSApplication.shared
        let original = app.activationPolicy()
        defer { app.setActivationPolicy(original) }
        if original != .regular { XCTAssertTrue(app.setActivationPolicy(.regular)) }

        func makeWindow() -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            return window
        }
        let main = makeWindow(), settings = makeWindow(), reopened = makeWindow()
        defer { [main, settings, reopened].forEach { $0.orderOut(nil) } }
        main.contentView = NSHostingView(rootView: MainWindowReference())
        main.orderFront(nil)
        settings.orderFront(nil)
        settings.performClose(nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(app.activationPolicy(), .regular)

        try XCTUnwrap(main.standardWindowButton(.closeButton)).performClick(nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(main.isVisible)
        XCTAssertEqual(app.activationPolicy(), .accessory)

        reopened.contentView = NSHostingView(rootView: MainWindowReference())
        reopened.orderFront(nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(reopened.isVisible)
        XCTAssertEqual(app.activationPolicy(), .regular)
        reopened.performClose(nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(app.activationPolicy(), .accessory)
    }

    private func port(excluding reserved: [Int] = []) throws -> Int {
        for _ in 0..<100 {
            let candidate = Int.random(in: 20_000...48_000)
            if !reserved.contains(candidate), (try? Loopback.check([candidate])) != nil { return candidate }
        }
        throw Problem("No free loopback port")
    }

    // Both protocols use a numeric loopback address, with no system resolver or proxy.
    private func exchange(_ service: Instance, _ request: String) throws -> String {
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        client.arguments = ["-w", "2", "127.0.0.1", String(service.port)]
        let input = Pipe(), output = Pipe()
        client.standardInput = input
        client.standardOutput = output
        try client.run()
        try input.fileHandleForWriting.write(contentsOf: Data(request.utf8))
        try input.fileHandleForWriting.close()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        client.waitUntilExit()
        return String(decoding: bytes, as: UTF8.self)
    }

    @MainActor
    private func window(_ store: Store) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 930, height: 590),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: ContentView(store: store))
        window.orderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    @MainActor
    private func start(_ item: Instance, in store: Store) async throws {
        store.start(item)
        while store.busy != nil { try await Task.sleep(nanoseconds: 25_000_000) }
        if let error = store.problem { throw Problem(error) }
        XCTAssertTrue(store.active.contains(item.id))
    }

    @MainActor
    func testClosingLastWindowKeepsServicesAndMonitoringUntilExplicitQuit() async throws {
        let app = NSApplication.shared
        guard let brew = Brew.detect(), brew.installed("nginx") != nil, brew.installed("memcached") != nil else {
            throw XCTSkip("Needs local Homebrew Nginx and Memcached")
        }
        let language: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        let store = Store(root: root.appendingPathComponent("workspace"))
        store.portState = .direct
        store.hostsWriter = { _ in XCTFail("Window changes must not modify hosts") }
        let delegate = AppDelegate(store: store)
        defer {
            delegate.finishMonitoring()
            language.apply()
            if store.runner.active.isEmpty { try? FileManager.default.removeItem(at: root) }
        }
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
        let folder = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let token = UUID().uuidString
        try Data(token.utf8).write(to: folder.appendingPathComponent("index.html"))
        let http = try port()
        var web = Instance(engine: .nginx, name: "Window test", port: http, tlsPort: try port(excluding: [http]))
        web.sites = [Site(host: "window.test", root: folder.path, php: "")]
        let cache = Instance(engine: .memcached, name: "Window cache", port: try port(excluding: web.ports))
        try store.save(Workspace(instances: [web, cache]))
        let request = "GET / HTTP/1.0\r\nHost: window.test\r\nConnection: close\r\n\r\n"
        let pid = store.runtime(web).appendingPathComponent("nginx.pid")
        let main = window(store)
        defer { main.orderOut(nil) }
        delegate.beginMonitoring()
        do {
            try await start(web, in: store)
            try await start(cache, in: store)
            let originalPID = try Data(contentsOf: pid)
            XCTAssertTrue(try exchange(web, request).hasSuffix(token))
            XCTAssertTrue(try exchange(cache, "set probe 0 0 \(token.utf8.count)\r\n\(token)\r\nquit\r\n").contains("STORED"))

            let close = try XCTUnwrap(main.standardWindowButton(.closeButton))
            close.performClick(nil)
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertFalse(main.isVisible)
            main.contentView = nil
            XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
            XCTAssertEqual(store.runner.active, [web.id, cache.id])
            XCTAssertTrue(try exchange(web, request).hasSuffix(token))
            XCTAssertTrue(try exchange(cache, "get probe\r\nquit\r\n").contains(token))

            // Simulate a process exiting without a Store action. Only the app's
            // background monitor can now update the state used by the menu.
            try await store.runner.stop(cache)
            let deadline = ContinuousClock.now.advanced(by: .seconds(6))
            while store.active.contains(cache.id), ContinuousClock.now < deadline {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertEqual(store.active, [web.id])
            XCTAssertTrue(store.problem?.contains(cache.name) == true)
            store.problem = nil
            try await start(cache, in: store)
            let reopened = window(store)
            defer { reopened.orderOut(nil) }
            XCTAssertTrue(reopened.isVisible)
            XCTAssertEqual(store.active, [web.id, cache.id])
            XCTAssertEqual(try Data(contentsOf: pid), originalPID)
            XCTAssertTrue(try exchange(web, request).hasSuffix(token))
            XCTAssertTrue(try exchange(cache, "version\r\nquit\r\n").contains("VERSION"))
            reopened.close()

            // Capture AppKit's termination reply without terminating the test host.
            var replies = [Bool]()
            let disposition = delegate.requestTermination { replies.append($0) }
            XCTAssertEqual(disposition, .terminateLater)
            let quitDeadline = ContinuousClock.now.advanced(by: .seconds(15))
            while replies.isEmpty, ContinuousClock.now < quitDeadline {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertEqual(replies, [true])
            XCTAssertTrue(store.runner.active.isEmpty)
            XCTAssertTrue(store.active.isEmpty)
            XCTAssertNoThrow(try Loopback.check([web.port, cache.port]))
            XCTAssertEqual(try Workspace.load(from: store.root).services, [web, cache])
            if !store.runner.active.isEmpty { try await store.shutdown() }
        } catch {
            delegate.finishMonitoring()
            try await Task { @MainActor in try await store.shutdown() }.value
            throw error
        }
    }
}
