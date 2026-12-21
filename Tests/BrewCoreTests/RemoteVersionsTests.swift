import XCTest
@testable import BrewCore

final class RemoteVersionsTests: XCTestCase {
    private func history(_ subjects: [String]) throws -> Data {
        try JSONSerialization.data(withJSONObject: subjects.map { ["commit": ["message": $0]] })
    }

    func testOnlyRequestedFormulaGoesToGitHub() throws {
        for engine in Engine.allCases {
            let request = try RemoteVersions.request(for: engine)
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.timeoutInterval, 8)
            let parts = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.scheme, "https")
            XCTAssertEqual(parts.host, "api.github.com")
            if engine == .mongodb {
                XCTAssertEqual(parts.path, "/repos/mongodb/homebrew-brew/contents/Formula")
                XCTAssertNil(parts.queryItems)
            } else {
                XCTAssertEqual(parts.path, "/repos/Homebrew/homebrew-core/commits")
                XCTAssertEqual(parts.queryItems, [
                    URLQueryItem(name: "path", value: "Formula/\(engine.rawValue.prefix(1))/\(engine.rawValue).rb"),
                    URLQueryItem(name: "per_page", value: "100")
                ])
            }
        }
    }

    func testExactBumpsOnlyInNewestFirstOrder() throws {
        let data = try history([
            "nginx 1.28.0\n\nSigned-off-by: contributor", "nginx: update 1.28.0 bottle.",
            "nginx 1.28.0", "nginx 1.26.3 (#123)", "nginx 1.26.3_1",
            "nginx 1.26.2 revision bump", "nginx: revision bump (openssl 3.0.0)",
            "nginx 1.25.1-rc1", "nginx 1.24.0; echo surprise", "nginx 1.24", "nginx 1.23.00",
            "nginx 1.22.1.2", "nginx 1.2.٣", "nginx@1.20 1.20.3", "mysql 8.4.0",
            "Merge pull request #12\n\nnginx 1.20.3", "nginx 1.20.2\r\n\r\nMore details."
        ])
        XCTAssertEqual(try RemoteVersions.parse(data, for: .nginx), [
            VersionEntry(formula: "nginx@1.28.0", version: "1.28.0"),
            VersionEntry(formula: "nginx@1.26.3", version: "1.26.3"),
            VersionEntry(formula: "nginx@1.20.2", version: "1.20.2")
        ])
    }

    func testMultipleEnginesAndOnlyTheSelectedOne() throws {
        let subjects = ["php 8.3.14", "mysql 8.4.1", "memcached 1.6.32", "mariadb 11.4.2", "redis 7.2.3"]
        let data = try history(subjects)
        for engine in [Engine.php, .mysql, .memcached, .mariadb, .redis] {
            let entries = try RemoteVersions.parse(data, for: engine)
            XCTAssertEqual(entries.count, 1)
            let entry = try XCTUnwrap(entries.first)
            XCTAssertTrue(subjects.contains(engine.rawValue + " " + (entry.version ?? "")))
            XCTAssertEqual(Brew.family(entry.formula), engine.rawValue)
        }
        XCTAssertEqual(try RemoteVersions.parse(data, for: .postgresql), [])
    }

    func testMongoOnlyListsOfficialCommunityFormulas() throws {
        let names = ["mongodb-community.rb", "mongodb-community@8.0.rb", "mongodb-community@7.0.rb",
                     "mongodb-community@8.0.rb", "mongodb-community-shell.rb", "mongodb-enterprise.rb",
                     "mongodb-community@latest.rb", "mongodb-community@7.0.rb.sh", "other/tap/mongodb-community.rb"]
        var files = names.map { ["name": $0, "type": "file"] }
        files.append(["name": "mongodb-community@6.0.rb", "type": "dir"])
        let data = try JSONSerialization.data(withJSONObject: files)
        XCTAssertEqual(try RemoteVersions.parse(data, for: .mongodb).map(\.formula),
                       ["mongodb-community", "mongodb-community@8.0", "mongodb-community@7.0"])
    }

    func testErrorPayloadsNeverCreateVersions() throws {
        XCTAssertThrowsError(try RemoteVersions.parse(Data(#"{"message":"rate limited"}"#.utf8), for: .nginx))
        XCTAssertThrowsError(try RemoteVersions.parse(Data("invalid".utf8), for: .mongodb))
        XCTAssertEqual(try RemoteVersions.parse(Data("[]".utf8), for: .memcached), [])
    }
}
