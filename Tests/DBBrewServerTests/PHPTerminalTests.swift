import BrewCore
import Foundation
import XCTest
@testable import DBBrewServer

final class PHPTerminalTests: XCTestCase {
    @MainActor
    func testMissingFilesDoNotFallBackToSystemPHP() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertThrowsError(try PHPTerminal.launcher(prefix: missing, ini: missing, brewPrefix: missing))
    }

    @MainActor
    func testSessionLoadsSelectedPHPAndINIAndRemovesLauncher() async throws {
        guard let brew = Brew.detect() else { throw XCTSkip("No local Homebrew") }
        let fm = FileManager.default
        let versions = Set(brew.localFormulas().filter { Brew.family($0) == "php" }
            .compactMap { brew.installed($0) }.filter { fm.isExecutableFile(atPath: $0.appendingPathComponent("bin/php").path) })
        guard !versions.isEmpty else { throw XCTSkip("No local Homebrew PHP CLI") }
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: home) }
        let ini = home.appendingPathComponent("my PHP '$(printf wrong)'.ini")
        try Data("memory_limit = 141M\n".utf8).write(to: ini)
        try Data("export PHPRC=/invalid\nexport PATH=/invalid\n".utf8).write(to: home.appendingPathComponent(".zshrc"))
        let original = ProcessInfo.processInfo.environment
        for (index, keg) in versions.enumerated() {
            // Exercise quoting and PATH precedence, even with special characters in the prefix.
            let prefix = home.appendingPathComponent("PHP '$(printf wrong)' \(index)")
            try fm.createSymbolicLink(at: prefix, withDestinationURL: keg)
            let file = try PHPTerminal.launcher(prefix: prefix, ini: ini, brewPrefix: brew.prefix)
            defer { try? fm.removeItem(at: file) }
            let process = Process()
            process.executableURL = file
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": home.path, "PHPRC": "/invalid",
                                   "PHP_INI_SCAN_DIR": "/invalid", "TERM": "dumb"]
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let commands = """
            command -v php
            php --ini
            php -r 'echo PHP_VERSION, "|", ini_get("memory_limit"), "|", php_ini_loaded_file(), PHP_EOL;'
            exit

            """
            try input.fileHandleForWriting.write(contentsOf: Data(commands.utf8))
            try input.fileHandleForWriting.close()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertFalse(fm.fileExists(atPath: file.path))
            XCTAssertTrue(text.contains(prefix.appendingPathComponent("bin/php").path), text)
            XCTAssertTrue(text.contains("Loaded Configuration File"), text)
            let loaded = try XCTUnwrap(text.components(separatedBy: "|141M|").dropFirst().first?
                .split(whereSeparator: \.isNewline).first, text)
            XCTAssertEqual(URL(fileURLWithPath: String(loaded)).resolvingSymlinksInPath().path,
                           ini.resolvingSymlinksInPath().path)
            XCTAssertFalse(text.contains("/invalid"), text)
            if let version = PHPVersion.pin("php", at: keg) {
                XCTAssertTrue(text.contains(String(version.dropFirst(4)) + "|141M|"), text)
            }
        }
        XCTAssertEqual(ProcessInfo.processInfo.environment["PATH"], original["PATH"])
        XCTAssertEqual(ProcessInfo.processInfo.environment["PHPRC"], original["PHPRC"])
    }
}
