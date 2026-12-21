import XCTest
import BrewCore

final class BrewCompatibilityTests: XCTestCase {
    func testVersionUsesTheClientLineAndStripsGitDistance() {
        XCTAssertEqual(BrewCompatibility.version(in: "Homebrew 7.0.9\nHomebrew/homebrew-core 8.0.0\n"), "7.0.9")
        XCTAssertEqual(BrewCompatibility.version(in: "Homebrew 7.0.14-4-gabcdef\r\n"), "7.0.14")
        XCTAssertEqual(BrewCompatibility.version(in: "Homebrew 10.12.123"), "10.12.123")
    }

    func testUnknownBuildsAndIncidentalVersionStringsDoNotClaimCompatibility() {
        for output in ["", "7.0.14", "Homebrew >=4.3.0 (shallow or no git repository)",
                       "Warning: Homebrew 9.0.0", "error\nHomebrew 7.0.14",
                       "Homebrew 7.0.14-rc1", "Homebrew 7.0.14-4-gNOTHEX", "Homebrew 7.0.14 extra"] {
            XCTAssertNil(BrewCompatibility.version(in: output), output)
        }
    }

    func testMinimumIsInclusiveAndComparisonIsNumeric() {
        for release in ["7.0.14", "7.0.100", "7.1.0", "8.0.0", "10.0.0"] {
            XCTAssertTrue(BrewCompatibility.supports(release), release)
        }
        for release in ["7.0.13", "7.0.9", "6.99.99", "7.1", "8.0.0.1", "07.0.14", "8.00.0",
                        "8.0.-1", "8.0.0beta", "8.０.0", "999999999999999999999999.0.0"] {
            XCTAssertFalse(BrewCompatibility.supports(release), release)
        }
    }

    func testBottleManifestFailureExplainsWhichClientToUpdate() throws {
        for message in [
            "Error: undefined method 'manifest_sha256' for an instance of BottleSpecification",
            "NoMethodError: undefined method \u{60}manifest_sha256' for #<BottleSpecification:0x123>",
            "undefined method 'manifest_sha256' for BottleSpecification"
        ] {
            let problem = try XCTUnwrap(BrewCompatibility.issue(in: "Loading openssl@4.rb\n" + message + "\n"))
            XCTAssertTrue(problem.localizedDescription.contains("Homebrew"))
            XCTAssertTrue(problem.localizedDescription.contains("7.0.14"))
        }
    }

    func testUnrelatedFormulaErrorsDoNotSuggestUpdatingHomebrew() {
        for message in ["", "Error: manifest_sha256 checksum mismatch for BottleSpecification",
                        "undefined method 'sha256' for BottleSpecification",
                        "undefined method 'manifest_sha256' for AnotherBottleSpecification",
                        "undefined method 'manifest_sha256' for Formula\nBottleSpecification",
                        "undefined method 'manifest_sha256_extra' for BottleSpecification"] {
            XCTAssertNil(BrewCompatibility.issue(in: message), message)
        }
    }
}
