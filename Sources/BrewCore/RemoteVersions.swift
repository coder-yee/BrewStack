import Foundation

/// Supplement local brew searches without installing a tap or sending workspace details.
public enum RemoteVersions {
    static func request(for engine: Engine) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        if engine == .mongodb {
            components.path = "/repos/mongodb/homebrew-brew/contents/Formula"
        } else {
            let name = engine.rawValue
            components.path = "/repos/Homebrew/homebrew-core/commits"
            components.queryItems = [
                URLQueryItem(name: "path", value: "Formula/\(name.prefix(1))/\(name).rb"),
                URLQueryItem(name: "per_page", value: "100")
            ]
        }
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("DB-Brew-Server", forHTTPHeaderField: "User-Agent")
        return request
    }

    public static func fetch(for engine: Engine, network: BrewNetwork = BrewNetwork()) async throws -> [VersionEntry] {
        try await fetch(for: engine, network: network, curl: URL(fileURLWithPath: "/usr/bin/curl"))
    }

    static func fetch(for engine: Engine, network: BrewNetwork, curl: URL) async throws -> [VersionEntry] {
        let data = try await download(request(for: engine), network: network, curl: curl)
        return try parse(data, for: engine)
    }

    static func stablePHP(network: BrewNetwork) async throws -> Data {
        let url = URL(string: "https://formulae.brew.sh/api/formula/php.json")!
        return try await download(URLRequest(url: url, timeoutInterval: 12), network: network,
                                  curl: URL(fileURLWithPath: "/usr/bin/curl"))
    }

    static func phpRelease(_ version: String, network: BrewNetwork) async throws -> Data {
        guard PHPRelease.valid(version),
              let url = URL(string: "https://www.php.net/releases/index.php?json&version=" + version)
        else { throw URLError(.badURL) }
        return try await download(URLRequest(url: url, timeoutInterval: 15), network: network,
                                     curl: URL(fileURLWithPath: "/usr/bin/curl"))
    }

    private static func download(_ request: URLRequest, network: BrewNetwork, curl: URL) async throws -> Data {
        // curl -q keeps user curlrc and OS proxy discovery out of this request.
        // An empty --proxy and --noproxy "*" explicitly request a direct connection.
        let proxy = network.proxy ?? ""
        try Task.checkCancellation()
        guard let url = request.url else { throw URLError(.badURL) }
        let process = Process()
        process.executableURL = curl
        var arguments = ["-q", "--fail", "--silent", "--compressed", "--proto", "=https",
                         "--max-time", String(Int(request.timeoutInterval)), "--proxy", proxy, "--noproxy", proxy.isEmpty ? "*" : ""]
        for (key, value) in request.allHTTPHeaderFields ?? [:] {
            arguments += ["--header", "\(key): \(value)"]
        }
        process.arguments = arguments + [url.absoluteString]
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        // The commits response can exceed the pipe capacity by several megabytes.
        let fm = FileManager.default
        let output = fm.temporaryDirectory.appendingPathComponent("dbbrew-history-" + UUID().uuidString)
        try Data().write(to: output, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: output) }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        process.standardOutput = handle
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        while process.isRunning { try await Task.sleep(nanoseconds: 80_000_000) }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else { throw URLError(.cannotLoadFromNetwork) }
        return try Data(contentsOf: output)
    }

    private struct FormulaFile: Decodable {
        let name: String
        let type: String
    }

    private struct Change: Decodable {
        struct Commit: Decodable { let message: String }
        let commit: Commit
    }

    static func parse(_ data: Data, for engine: Engine) throws -> [VersionEntry] {
        let decoder = JSONDecoder()
        var seen = Set<String>()
        if engine == .mongodb {
            return try decoder.decode([FormulaFile].self, from: data).compactMap { file in
                guard file.type == "file", file.name.hasSuffix(".rb") else { return nil }
                let formula = String(file.name.dropLast(3))
                guard !formula.contains("/"), Brew.family(formula) == engine.rawValue,
                      seen.insert(formula).inserted else { return nil }
                return VersionEntry(formula: formula)
            }
        }

        // Only the canonical bump subject qualifies. A bottle rebuild, revision or
        // mention in the commit body does not establish an extractable release.
        let prefix = engine.rawValue + " "
        let release = #/((?:0|[1-9][0-9]{0,4})(?:\.(?:0|[1-9][0-9]{0,4})){2,3})(?: \(#[0-9]+\))?/#
        return try decoder.decode([Change].self, from: data).compactMap { change in
            let subject = change.commit.message.prefix { !$0.isNewline }
            guard subject.hasPrefix(prefix),
                  let match = subject.dropFirst(prefix.count).wholeMatch(of: release) else { return nil }
            let version = String(match.1)
            let formula = "\(engine.rawValue)@\(version)"
            guard Brew.family(formula) == engine.rawValue, seen.insert(formula).inserted else { return nil }
            return VersionEntry(formula: formula, version: version)
        }
    }
}
