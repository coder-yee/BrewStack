import XCTest
import SwiftUI
import BrewCore
@testable import DBBrewServer

final class PreferencesTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("偏好设置 \(UUID())", isDirectory: true)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    func testFirstLaunchFollowsSystemWithoutCreatingSettingsOrOverridingHomebrew() throws {
        let settings = try AppPreferences.load(from: root)
        XCTAssertEqual(settings.appearance, .system)
        XCTAssertNil(settings.appearance.scheme)
        XCTAssertEqual(settings.language, .system)
        XCTAssertEqual(settings.selected.id, "default")
        XCTAssertTrue(settings.customMirrors.isEmpty)
        XCTAssertFalse(settings.proxy.enabled)
        XCTAssertEqual(try settings.network(), BrewNetwork())
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testSystemLanguagePicksFirstSupportedLocaleWithEnglishFallback() {
        XCTAssertEqual(AppLanguage.system.resolved(using: ["ja-JP", "zh-Hans-CN", "en-GB"]), .chinese)
        XCTAssertEqual(AppLanguage.system.resolved(using: ["zh-Hant-TW", "en-US"]), .chinese)
        XCTAssertEqual(AppLanguage.system.resolved(using: ["fr-FR", "en-AU", "zh-Hans"]), .english)
        XCTAssertEqual(AppLanguage.system.resolved(using: ["de-DE"]), .english)
        XCTAssertEqual(AppLanguage.system.resolved(using: []), .english)
    }

    func testExplicitLanguageAndAppearanceSurviveRelaunchWithoutApplyingGlobally() throws {
        var settings = AppPreferences()
        settings.language = .chinese
        settings.appearance = .dark
        _ = try settings.save(to: root)
        let chinese = try AppPreferences.load(from: root)
        XCTAssertEqual(chinese.language.resolved(using: ["en-US"]), .chinese)
        XCTAssertEqual(chinese.language.locale.identifier, "zh-Hans")
        XCTAssertEqual(chinese.appearance.scheme, .dark)

        settings.language = .english
        settings.appearance = .light
        _ = try settings.save(to: root)
        let english = try AppPreferences.load(from: root)
        XCTAssertEqual(english.language.resolved(using: ["zh-CN"]), .english)
        XCTAssertEqual(english.language.locale.identifier, "en")
        XCTAssertEqual(english.appearance.scheme, .light)
    }

    func testPresetDerivesAPIAndPersistsNormalizedProxy() throws {
        var settings = AppPreferences()
        settings.mirrorID = "tuna"
        settings.proxy = BrewProxy(enabled: true, kind: .https, ip: " 127.0.0.1 ", port: " 8443\n")
        _ = try settings.save(to: root)
        let loaded = try AppPreferences.load(from: root)
        XCTAssertEqual(loaded.selected.id, "tuna")
        XCTAssertEqual(try loaded.network(), BrewNetwork(
            api: "https://mirrors.tuna.tsinghua.edu.cn/homebrew-bottles/api",
            bottles: "https://mirrors.tuna.tsinghua.edu.cn/homebrew-bottles",
            proxy: "https://127.0.0.1:8443"))
    }

    func testCreateEditAndDeleteMirrorPreservesWorkspaceAndSelection() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = root.appendingPathComponent("workspace.json")
        let original = Data("{\n  \"instances\" : []\n}\n".utf8)
        try original.write(to: workspace)

        var settings = try AppPreferences.load(from: root)
        let mirror = BrewMirror(name: " Lab ", bottles: " https://mirror.example/bottles/// ")
        try settings.upsert(mirror)
        _ = try settings.save(to: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("settings.json").path))
        settings = try AppPreferences.load(from: root)
        XCTAssertEqual(settings.selected.id, mirror.id)
        XCTAssertEqual(settings.selected.name, "Lab")
        XCTAssertEqual(try settings.network(), BrewNetwork(api: "https://mirror.example/bottles/api",
                                                           bottles: "https://mirror.example/bottles"))

        var edited = settings.selected
        edited.name = "Lab 2"
        edited.api = "https://metadata.example/api/"
        try settings.upsert(edited)
        _ = try settings.save(to: root)
        settings = try AppPreferences.load(from: root)
        XCTAssertEqual(settings.customMirrors.count, 1)
        XCTAssertEqual(settings.selected.id, mirror.id)
        XCTAssertEqual(settings.selected.name, "Lab 2")
        XCTAssertEqual(try settings.network(), BrewNetwork(api: "https://metadata.example/api",
                                                           bottles: "https://mirror.example/bottles"))

        settings.removeMirror(mirror.id)
        _ = try settings.save(to: root)
        let removed = try AppPreferences.load(from: root)
        XCTAssertTrue(removed.customMirrors.isEmpty)
        XCTAssertEqual(removed.mirrorID, "default")
        XCTAssertEqual(try removed.network(), BrewNetwork())
        XCTAssertEqual(try Data(contentsOf: workspace), original)
    }

    func testDuplicateNamesAndPresetEditsLeaveTheSelectionUnchanged() throws {
        var settings = AppPreferences()
        try settings.upsert(BrewMirror(name: "Lab", bottles: "https://lab.example"))
        let before = settings
        XCTAssertThrowsError(try settings.upsert(BrewMirror(name: " lab ", bottles: "https://other.example")))
        XCTAssertThrowsError(try settings.upsert(BrewMirror(id: "tuna", name: "Shadow", bottles: "https://shadow.example")))
        settings.removeMirror("tuna")
        XCTAssertEqual(settings, before)
    }

    func testMirrorRejectsCredentialsNonHTTPAndUnsafeAddressesForBothEndpoints() throws {
        var settings = AppPreferences()
        for address in ["ftp://mirror.example", "file:///tmp/mirror", "https://", "mirror.example",
                        "https://user:pass@mirror.example", "https://user@mirror.example",
                        "https://mirror.example?token=bad", "https://mirror.example/#fragment",
                        "https://mirror.example:65536", "https://mirror.example/path here",
                        "https://mirror.example\\path", "https://mirror.example/\npath"] {
            XCTAssertThrowsError(try settings.upsert(BrewMirror(name: "Lab", bottles: address)), address)
            XCTAssertThrowsError(try settings.upsert(BrewMirror(name: "Lab", bottles: "https://lab.example", api: address)), address)
        }
        XCTAssertTrue(settings.customMirrors.isEmpty)
        XCTAssertEqual(settings.mirrorID, "default")
    }

    func testInvalidSavedSelectionOrDuplicateIdentitiesFailWithoutRewritingSettings() throws {
        let file = root.appendingPathComponent("settings.json")
        var settings = AppPreferences()
        settings.mirrorID = "ustc"
        _ = try settings.save(to: root)
        let original = try Data(contentsOf: file)
        settings.mirrorID = "unknown"
        XCTAssertThrowsError(try settings.save(to: root))
        XCTAssertEqual(try Data(contentsOf: file), original)

        let mirror = BrewMirror(name: "Lab", bottles: "https://lab.example")
        settings.mirrorID = mirror.id
        settings.customMirrors = [mirror, mirror]
        let invalid = try JSONEncoder().encode(settings)
        try invalid.write(to: file)
        XCTAssertThrowsError(try AppPreferences.load(from: root))
        XCTAssertEqual(try Data(contentsOf: file), invalid)
    }

    func testProxyAcceptsIPv4AndBracketsIPv6WhileDisabledIgnoresDraftFields() throws {
        var settings = AppPreferences()
        settings.proxy = BrewProxy(enabled: false, kind: .socks5, ip: "unfinished", port: "")
        XCTAssertEqual(try settings.network(), BrewNetwork())
        settings.proxy = BrewProxy(enabled: true, kind: .http, ip: "192.0.2.1", port: "1")
        XCTAssertEqual(try settings.network(), BrewNetwork(proxy: "http://192.0.2.1:1"))
        settings.proxy = BrewProxy(enabled: true, kind: .socks5, ip: "2001:db8::1", port: "65535")
        XCTAssertEqual(try settings.network(), BrewNetwork(proxy: "socks5h://[2001:db8::1]:65535"))
    }

    func testEnabledProxyRejectsInvalidIPAndPortBeforeSaving() throws {
        var settings = AppPreferences()
        for ip in ["", "localhost", "http://127.0.0.1", "127.0.0.256", "user@127.0.0.1",
                   "127.0.0.1\0suffix", "2001:db8:::1"] {
            settings.proxy = BrewProxy(enabled: true, ip: ip, port: "8080")
            XCTAssertThrowsError(try settings.save(to: root), ip)
        }
        for port in ["", "0", "-1", "65536", "+8080", "80.5", "8080/path"] {
            settings.proxy = BrewProxy(enabled: true, ip: "127.0.0.1", port: port)
            XCTAssertThrowsError(try settings.save(to: root), port)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("settings.json").path))
    }
}
