import Foundation
import SwiftUI
import XCTest
import BrewCore
@testable import DBBrewServer

final class SiteRowDetailsTests: XCTestCase {
    @MainActor
    func testSiteButtonIsIndependentOfDomainAndFolder() async throws {
        _ = NSApplication.shared
        let service = Instance(engine: .nginx, name: "Web", port: 80)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 685, height: ServiceColumns.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        var actions = 0, edits = 0
        for running in [true, false] {
            for enabled in [true, false] {
                let site = Site(host: "site.test", root: "/Sites", php: "", https: true, isEnabled: enabled)
                let details = SiteRowDetails(site: site, service: service, phpVersion: nil, needsTrust: false)
                let row = SiteTableRow(details: details, serviceRunning: running, busy: false,
                                       needsInstall: false, canStart: true,
                                       toggle: { actions += 1 }, changeStartup: { XCTFail("Changed startup") }, visit: { XCTFail("Opened site") },
                                       reveal: { XCTFail("Opened folder") }, edit: { edits += 1 },
                                       remove: { XCTFail("Removed a site without permission") })
                let content = NSHostingView(rootView: row.frame(width: 685, height: ServiceColumns.height))
                window.contentView = content
                content.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 40_000_000)
                let before = actions
                // Target only this window. Neither edit nor toggle should activate
                // the domain, reveal the folder, or remove the site.
                for x in [CGFloat(685) - ServiceColumns.actions(true) + 32, CGFloat(685 - 55)] {
                    for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let click = try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: NSPoint(x: x, y: ServiceColumns.height / 2),
                            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                        window.sendEvent(click)
                    }
                    try await Task.sleep(nanoseconds: 40_000_000)
                }
                XCTAssertEqual(actions, before + 1)
                XCTAssertEqual(edits, before + 1)
            }
        }
    }

    @MainActor
    func testRemovePromptsBeforeExecutingAndCancelKeepsSite() async throws {
        _ = NSApplication.shared
        let service = Instance(engine: .nginx, name: "Web", port: 8080)
        let site = Site(host: "confirm.test", root: "/Sites", php: "")
        let details = SiteRowDetails(site: site, service: service, phpVersion: nil, needsTrust: false)
        var removals = 0
        let row = SiteTableRow(details: details, serviceRunning: true, busy: false,
                               needsInstall: false, canStart: true,
                               toggle: { XCTFail("Toggle") }, changeStartup: { XCTFail("Changed startup") }, visit: { XCTFail("Visit") },
                               reveal: { XCTFail("Open") }, edit: { XCTFail("Edit") }, remove: { removals += 1 })
        @MainActor func buttons(_ view: NSView) -> [NSButton] {
            if let button = view as? NSButton { return [button] }
            return view.subviews.flatMap(buttons)
        }
        for title in [tr("取消", "Cancel"), tr("移除站点", "Remove Site")] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 685, height: ServiceColumns.height),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.alphaValue = 0
            window.contentView = NSHostingView(rootView: row.frame(width: 685, height: ServiceColumns.height))
            window.orderFront(nil)
            window.contentView?.layoutSubtreeIfNeeded()
            defer {
                if let sheet = window.attachedSheet { window.endSheet(sheet) }
                window.orderOut(nil)
            }
            try await Task.sleep(nanoseconds: 120_000_000)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let click = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 668, y: ServiceColumns.height / 2),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(click)
            }
            for _ in 0..<40 {
                if window.attachedSheet != nil { break }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            XCTAssertEqual(removals, 0)
            let content = try XCTUnwrap(window.attachedSheet?.contentView, "No confirmation for " + title)
            let choices = buttons(content)
            let button = try XCTUnwrap(choices.first { $0.title == title }, "Missing confirmation action " + title)
            button.performClick(nil)
            for _ in 0..<40 {
                if window.attachedSheet == nil { break }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
        }
        XCTAssertEqual(removals, 1)
    }

    func testStaticHTTPShowsTheOriginalFolderAndOmitsDefaultPortFromAddress() {
        let folder = NSHomeDirectory() + "/Sites/中文站点 & Docs/public"
        let site = Site(host: "docs.test", root: folder, php: "")
        let service = Instance(engine: .nginx, name: "Development", port: 80)
        let row = SiteRowDetails(site: site, service: service, phpVersion: nil, needsTrust: false)

        XCTAssertEqual(row.domain, "docs.test")
        XCTAssertEqual(row.type, tr("静态", "Static"))
        XCTAssertEqual(row.location, folder)
        XCTAssertEqual(row.ports, "80")
        XCTAssertEqual(row.address, "http://docs.test")
        XCTAssertFalse(row.needsTrust)
    }

    func testPHPUsesTheResolvedVersionAndSiteSpecificPortsOnASharedService() {
        let plain = Site(host: "plain.test", root: "/Volumes/Projects/Plain", php: "")
        let php = Site(host: "shop.test", root: "/Volumes/Projects/My Shop/public", php: "php@8.5.12", https: true)
        var service = Instance(engine: .nginx, name: "Shared", port: 8080, tlsPort: 8443)
        service.sites = [plain, php]

        let first = SiteRowDetails(site: plain, service: service, phpVersion: nil, needsTrust: false)
        XCTAssertEqual(first.ports, "8080")
        XCTAssertEqual(first.address, "http://plain.test:8080")
        XCTAssertFalse(first.needsTrust)

        let second = SiteRowDetails(site: php, service: service, phpVersion: "PHP 8.5.12", needsTrust: true)
        XCTAssertEqual(second.domain, "shop.test")
        XCTAssertEqual(second.type, "PHP 8.5.12")
        XCTAssertEqual(second.location, php.root)
        XCTAssertEqual(second.ports, "8080 / 8443")
        XCTAssertEqual(second.address, "https://shop.test:8443")
        XCTAssertTrue(second.needsTrust)
    }

    func testReverseProxySeparatesItsTargetFromPublicHTTPAndHTTPSPorts() {
        let site = Site(host: "api.test", root: "/unused", php: "", https: true, proxyPort: 3000)
        let service = Instance(engine: .nginx, name: "Gateway", port: 80, tlsPort: 443)
        let row = SiteRowDetails(site: site, service: service, phpVersion: nil, needsTrust: false)

        XCTAssertEqual(row.domain, "api.test")
        XCTAssertEqual(row.type, tr("反向代理", "Reverse Proxy"))
        XCTAssertEqual(row.location, "127.0.0.1:3000")
        XCTAssertEqual(row.ports, "80 / 443")
        XCTAssertEqual(row.address, "https://api.test")
        XCTAssertFalse(row.needsTrust)
    }

    func testLongPortPairsGetSpaceWithoutChangingDomainAlignment() {
        var web = Instance(engine: .nginx, name: "Web", port: 80, tlsPort: 443)
        web.sites = [Site(host: "test.local", root: "/Sites", php: "", https: true)]
        web.port = 65535
        web.tlsPort = 65534
        let measured = ("65535 / 65534" as NSString).size(withAttributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        ])
        XCTAssertGreaterThanOrEqual(ServiceColumns.port, measured.width)
        let row = SiteRowDetails(site: web.sites[0], service: web, phpVersion: nil, needsTrust: false)
        XCTAssertEqual(row.ports, "65535 / 65534")
        XCTAssertEqual(row.address, "https://test.local:65534")
        XCTAssertEqual(row.portDescription, "HTTP 65535 · HTTPS 65534")
    }

    func testDefaultPortElisionDependsOnScheme() {
        let service = Instance(engine: .nginx, name: "Custom ports", port: 443, tlsPort: 80)
        var site = Site(host: "custom.test", root: "/Sites/custom", php: "")
        let http = SiteRowDetails(site: site, service: service, phpVersion: nil, needsTrust: false)
        XCTAssertEqual(http.address, "http://custom.test:443")
        site.https = true
        let https = SiteRowDetails(site: site, service: service, phpVersion: nil, needsTrust: true)
        XCTAssertEqual(https.address, "https://custom.test:80")
        XCTAssertEqual(https.ports, "443 / 80")
        XCTAssertTrue(https.needsTrust)
    }
}
