import Foundation
import XCTest
@testable import BrewCore

final class SiteRulesTests: XCTestCase {
    private let site = Site(host: "localhost.php", root: "/tmp", php: "php@8.5.12", https: true)

    func testOldWorkspaceRetainsItsPHPBindingAndDefaultRules() throws {
        let data = Data(#"{"id":"66715B22-6748-4BE5-BE59-EFEA4A24F3E7","host":"localhost.php","root":"/tmp","php":"php@8.5.12","https":true}"#.utf8)
        let restored = try JSONDecoder().decode(Site.self, from: data)
        XCTAssertEqual(restored.php, site.php)
        XCTAssertTrue(restored.https)
        let rules = try SiteRules(restored)
        XCTAssertEqual(rules.indexes, ["index.php", "index.html", "index.htm"])
        XCTAssertEqual(rules.directives, ["try_files $uri $uri/ /index.php?$query_string;"])
    }

    func testCustomValuesRoundTripAndUseTheSitesOwnFallback() throws {
        var copy = site
        copy.indexFiles = "home.html, router.php index.htm"
        copy.rewriteRules = "# detail\r\nrewrite ^/item/([0-9]{1,6})$ /router.php?id=$1 last;"
        let encoded = try JSONEncoder().encode(copy)
        let decoded = try JSONDecoder().decode(Site.self, from: encoded)
        XCTAssertEqual(copy, decoded)
        let rules = try SiteRules(decoded)
        XCTAssertEqual(rules.indexes, ["home.html", "router.php", "index.htm"])
        XCTAssertEqual(rules.directives.last, "try_files $uri $uri/ /router.php?$query_string;")
        XCTAssertEqual(rules.directives.count, 2)
    }

    func testPastedRootLocationAndExplicitFallback() throws {
        var copy = site
        copy.rewriteRules = "location / {\n  try_files $uri $uri/ /loader.php?$args;\n}"
        XCTAssertEqual(try SiteRules(copy).directives, ["try_files $uri $uri/ /loader.php?$args;"])
        copy.php = ""
        copy.rewriteRules = ""
        XCTAssertEqual(try SiteRules(copy).indexes, ["index.html", "index.htm"])
        XCTAssertEqual(try SiteRules(copy).directives, ["try_files $uri $uri/ =404;"])
    }

    func testInvalidOrUnsafeDirectivesAreNotWrittenIntoNginx() {
        var copy = site
        for bad in ["include /etc/file;", "location / { return 200; }", "rewrite ^ /a; }",
                    "rewrite ^ /index.php break;", "rewrite [ /index.php last;",
                    "rewrite ^ https://example.invalid last;", "rewrite ^ //bad last;",
                    "try_files $uri /index.php =404;", "try_files $uri /../config;",
                    "try_files $uri =404;\ntry_files $uri /secret;", "rewrite ^ /index.php;\0",
                    "try_files $uri =404; include x;"] {
            copy.rewriteRules = bad
            XCTAssertThrowsError(try SiteRules(copy), bad)
        }
        copy.rewriteRules = ""
        for bad in ["../home", "/tmp/x", "test.php; root x", "a$var", "a}"] {
            copy.indexFiles = bad
            XCTAssertThrowsError(try SiteRules(copy), bad)
        }
        copy.php = ""
        copy.indexFiles = "index.php"
        XCTAssertThrowsError(try SiteRules(copy))
    }
}
