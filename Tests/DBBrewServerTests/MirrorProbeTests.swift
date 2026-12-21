import Foundation
import XCTest
@testable import DBBrewServer

final class MirrorProbeTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let custom = BrewMirror(name: "Custom", bottles: "https://bottles.example/homebrew",
                                    api: "https://metadata.example/api")

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func testOnlySuccessfulPairsMoveAheadAndSavedSelectionSurvivesReordering() throws {
        var settings = AppPreferences()
        try settings.upsert(custom)
        let original = settings.mirrors
        let passed = MirrorProbe.Result(api: true, bottle: true, milliseconds: 35)
        let scores: [String: MirrorProbe.Result] = [
            "tuna": passed, "nju": passed,
            "hit": .init(api: true, bottle: true, milliseconds: 14),
            "ustc": .init(api: false, bottle: true, milliseconds: 1),
            custom.id: .init(api: true, bottle: false, milliseconds: 2)
        ]
        let displayed = MirrorProbe.sorted(original, by: scores)
        XCTAssertEqual(Array(displayed.prefix(3).map(\.id)), ["hit", "tuna", "nju"])
        XCTAssertEqual(Array(displayed.dropFirst(3)), original.filter { scores[$0.id]?.available != true })
        XCTAssertEqual(settings.selected, custom)
        XCTAssertEqual(settings.mirrors, original)
        _ = try settings.save(to: root)
        XCTAssertEqual(try AppPreferences.load(from: root).selected, custom)
    }

    func testRealBottlePathDependsOnMirrorAndOnlyDefaultUsesAnonymousOCIHeader() throws {
        let first = try XCTUnwrap(BrewMirror.presets.first)
        let api = MirrorProbe.Resource.api
        let bottle = MirrorProbe.Resource.bottle
        XCTAssertEqual(api.arguments(for: first, proxy: nil).last, "https://formulae.brew.sh/api/formula.jws.json")
        let official = bottle.arguments(for: first, proxy: nil)
        XCTAssertTrue(official.contains("Authorization: Bearer QQ=="))
        XCTAssertTrue(try XCTUnwrap(official.last).hasPrefix("https://ghcr.io/v2/homebrew/core/mkcert/blobs/sha256:"))
        XCTAssertEqual(api.arguments(for: custom, proxy: nil).last, "https://metadata.example/api/formula.jws.json")
        for item in Array(BrewMirror.presets.dropFirst()) + [custom] {
            let args = bottle.arguments(for: item, proxy: nil)
            XCTAssertFalse(args.contains("--header"))
            XCTAssertEqual(args.last, item.bottles + "/mkcert-1.4.4.\(MirrorProbe.Resource.tag).bottle.tar.gz")
            if item.id != custom.id {
                XCTAssertTrue(item.bottles.hasPrefix("https://"))
                XCTAssertEqual(item.apiURL, item.bottles + "/api")
            }
        }
    }

    func testBothRequestsBoundTheirResponseAndHonorDirectAndProxiedModes() throws {
        for resource in [MirrorProbe.Resource.api, .bottle] {
            for proxy in [nil, "http://127.0.0.1:1234", "https://127.0.0.1:443", "socks5h://[::1]:1086"] {
                let args = resource.arguments(for: custom, proxy: proxy)
                func value(_ option: String) throws -> String { args[try XCTUnwrap(args.firstIndex(of: option)) + 1] }
                XCTAssertEqual(args.first, "-q")
                XCTAssertEqual(try value("--proxy"), proxy ?? "")
                XCTAssertEqual(try value("--noproxy"), proxy == nil ? "*" : "")
                XCTAssertEqual(try value("--range"), "0-127")
                XCTAssertEqual(try value("--max-filesize"), "128")
                XCTAssertEqual(try value("--proto-redir"), "=https")
                XCTAssertEqual(try value("--max-time"), "8")
            }
        }
    }

    func testHTMLChallengesTruncationAndUnrelatedArchivesAreNeverSuccessful() {
        let html = response(Data("<!DOCTYPE html>".utf8))
        let gzip = response(Data([31, 139, 8, 8]))
        XCTAssertTrue(MirrorProbe.Resource.api.accepts(apiResponse))
        XCTAssertTrue(MirrorProbe.Resource.bottle.accepts(bottleResponse))
        for resource in [MirrorProbe.Resource.api, .bottle] {
            XCTAssertFalse(resource.accepts(html))
            XCTAssertFalse(resource.accepts(gzip))
            XCTAssertFalse(resource.accepts(apiResponse.dropLast()))
            XCTAssertFalse(resource.accepts(bottleResponse + Data([0])))
            XCTAssertFalse(resource.accepts(Data(apiResponse.prefix(128)) + Data("200".utf8)))
        }
    }

    @MainActor
    func testInjectedCurlChecksTheTwoEndpointsIndependentlyWithoutNetwork() async throws {
        let fake = try stub(#"""
        for url in "$@"; do :; done
        case "$url" in
          https://metadata.example/*) cat "$base/api" ;;
          https://bottles.example/*) cat "$base/bottle" ;;
          *) exit 22 ;;
        esac
        """#)
        try apiResponse.write(to: root.appendingPathComponent("api"))
        try bottleResponse.write(to: root.appendingPathComponent("bottle"))
        let bad = BrewMirror(name: "Broken", bottles: "https://bad.example", api: custom.api)
        let request = MirrorProbe.Request(mirrors: [custom, bad], proxy: BrewProxy(), refresh: 0)
        let recorded = Results()
        try await fake.check(request) { id, score in recorded.add(id, score) }
        XCTAssertEqual(recorded.values[custom.id]?.available, true)
        XCTAssertEqual(recorded.values[bad.id]?.api, true)
        XCTAssertEqual(recorded.values[bad.id]?.bottle, false)
        XCTAssertEqual(recorded.values[bad.id]?.available, false)
    }

    func testInvalidProxyNeverFallsBackToDirectAndCancelledChecksPublishNothing() async throws {
        let fake = try stub(#"""
        : > "$base/started"
        exec sleep 15
        """#)
        let started = root.appendingPathComponent("started")
        let invalid = MirrorProbe.Request(mirrors: [custom], proxy: BrewProxy(enabled: true, port: "0"), refresh: 0)
        do {
            try await fake.check(invalid) { _, _ in XCTFail("Invalid proxy published a result") }
            XCTFail("Invalid proxy was accepted")
        } catch { XCTAssertFalse(FileManager.default.fileExists(atPath: started.path)) }

        let valid = MirrorProbe.Request(mirrors: [custom], proxy: BrewProxy(), refresh: 1)
        let task = Task { try await fake.check(valid) { _, _ in XCTFail("Cancelled check published a result") } }
        // Test cancellation after the probe starts, independently of how
        // long macOS takes to launch the stub during a parallel build.
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: started.path), ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        task.cancel()
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path))
        do { try await task.value; XCTFail("Cancellation did not propagate") }
        catch is CancellationError {}
    }

    @MainActor private final class Results {
        var values: [String: MirrorProbe.Result] = [:]
        func add(_ id: String, _ result: MirrorProbe.Result) { values[id] = result }
    }

    private func response(_ prefix: Data) -> Data {
        prefix + Data(repeating: 0, count: 128 - prefix.count) + Data("206".utf8)
    }

    private var apiResponse: Data { response(Data(#"{"payload":"[\n  {\"name\":\"a2ps\""#.utf8)) }
    private var bottleResponse: Data {
        response(Data([31, 139, 8, 8, 0, 0, 0, 0, 0, 3]) + Data("mkcert-bottle.tar\0".utf8))
    }
    private func stub(_ code: String) throws -> MirrorProbe {
        let file = root.appendingPathComponent("curl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(("#!/bin/sh\nset -eu\nbase=$(dirname \"$0\")\n" + code + "\n").utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return MirrorProbe(curl: file)
    }
}
