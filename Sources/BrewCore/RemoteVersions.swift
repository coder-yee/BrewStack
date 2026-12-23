import Foundation

/// Supplement local brew searches without installing a tap or sending workspace details.
public enum RemoteVersions {
    private static func path(for engine: Engine) -> String {
        "Formula/\(engine.rawValue.prefix(1))/\(engine.rawValue).rb"
    }

    static func request(for engine: Engine, page: Int = 1, legacy: Bool = false) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        if engine == .mongodb {
            components.path = "/repos/mongodb/homebrew-brew/contents/Formula"
        } else {
            components.path = "/repos/Homebrew/homebrew-core/commits"
            components.queryItems = [
                URLQueryItem(name: "path", value: legacy ? "Formula/\(engine.rawValue).rb" : path(for: engine)),
                URLQueryItem(name: "per_page", value: "100")
            ]
            if page > 1 { components.queryItems?.append(URLQueryItem(name: "page", value: String(page))) }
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

    static func phpSource(_ archive: PHPSourceArchive, network: BrewNetwork) async throws -> Data {
        try await download(URLRequest(url: URL(string: archive.urlString)!, timeoutInterval: 240),
                           network: network, curl: URL(fileURLWithPath: "/usr/bin/curl"), limit: PHPBundledSource.limit)
    }

    static func phpRelease(_ version: String, network: BrewNetwork) async throws -> Data {
        guard PHPRelease.valid(version),
              let url = URL(string: "https://www.php.net/releases/index.php?json&version=" + version)
        else { throw URLError(.badURL) }
        return try await download(URLRequest(url: url, timeoutInterval: 15), network: network,
                                     curl: URL(fileURLWithPath: "/usr/bin/curl"))
    }

    /// Limit lookup to the requested formula's own commits. Never follow a URL
    /// from a response, or fetch a moving branch after resolving the revision.
    static func historicalSource(for engine: Engine, version: String, network: BrewNetwork, curl: URL) async throws -> Data {
        let name = engine.rawValue + "@" + version
        guard engine != .mongodb, Brew.Formula(name)?.exactVersion == version else { throw URLError(.badURL) }
        var page = 1
        var legacy = false
        for _ in 0..<3 {
            let query = try request(for: engine, page: page, legacy: legacy)
            let data = try await download(query, network: network, curl: curl)
            let changes = try JSONDecoder().decode([Change].self, from: data)
            if let change = changes.first(where: { $0.release(for: engine)?.version == version }) {
                guard let sha = change.sha, sha.wholeMatch(of: #/[0-9a-f]{40}/#) != nil else {
                    throw URLError(.cannotParseResponse)
                }
                var file = query
                let path = legacy ? "Formula/\(engine.rawValue).rb" : path(for: engine)
                file.url = URL(string: "https://api.github.com/repos/Homebrew/homebrew-core/contents/\(path)?ref=\(sha)")
                file.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
                return try await download(file, network: network, curl: curl, limit: HistoricalFormula.maxBytes)
            }
            if changes.count == 100 {
                page += 1
            } else if !legacy && !changes.isEmpty {
                // Older core revisions predate the letter subdirectories.
                legacy = true
                page = 1
            } else { break }
        }
        throw Problem(tr("未找到 \(name) 的官方历史配方，请选择其他版本。",
                         "No matching official formula found for \(name). Choose another version."))
    }

    private static func download(_ request: URLRequest, network: BrewNetwork, curl: URL,
                                 limit: Int = 4 * 1024 * 1024) async throws -> Data {
        // curl -q keeps user curlrc and OS proxy discovery out of this request.
        // An empty --proxy and --noproxy "*" explicitly request a direct connection.
        let proxy = network.proxy ?? ""
        try Task.checkCancellation()
        guard let url = request.url else { throw URLError(.badURL) }
        let process = Process()
        process.executableURL = curl
        var arguments = ["-q", "--fail", "--silent", "--compressed", "--proto", "=https",
                         "--max-filesize", String(limit), "--max-time", String(Int(request.timeoutInterval)),
                         "--proxy", proxy, "--noproxy", proxy.isEmpty ? "*" : ""]
        for (key, value) in request.allHTTPHeaderFields ?? [:] {
            arguments += ["--header", "\(key): \(value)"]
        }
        process.arguments = arguments + [url.absoluteString]
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        // Bound decoded bytes as well as the transfer size. Older curl versions
        // cannot enforce --max-filesize for a chunked response.
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let reader = pipe.fileHandleForReading
                    defer { try? reader.close() }
                    do {
                        var bytes = Data()
                        while let chunk = try reader.read(upToCount: 65536), !chunk.isEmpty {
                            guard bytes.count + chunk.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
                            bytes.append(chunk)
                        }
                        continuation.resume(returning: bytes)
                    } catch {
                        if process.isRunning { process.terminate() }
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        // A pipe can reach EOF before Foundation has observed process exit.
        // Never wait on the reader thread's run loop for that notification.
        defer { if process.isRunning { process.terminate() } }
        while process.isRunning { try await Task.sleep(nanoseconds: 20_000_000) }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else { throw URLError(.cannotLoadFromNetwork) }
        return data
    }

    private struct FormulaFile: Decodable {
        let name: String
        let type: String
    }

    private struct Change: Decodable {
        struct Commit: Decodable { let message: String }
        let sha: String?
        let commit: Commit

        // The picker and installer must agree on the exact bump subject.
        func release(for engine: Engine) -> VersionEntry? {
            let prefix = engine.rawValue + " "
            let subject = commit.message.prefix { !$0.isNewline }
            let release = #/((?:0|[1-9][0-9]{0,4})(?:\.(?:0|[1-9][0-9]{0,4})){2,3})(?: \(#[0-9]+\))?/#
            guard subject.hasPrefix(prefix),
                  let match = subject.dropFirst(prefix.count).wholeMatch(of: release) else { return nil }
            let version = String(match.1)
            let formula = "\(engine.rawValue)@\(version)"
            guard Brew.family(formula) == engine.rawValue else { return nil }
            return VersionEntry(formula: formula, version: version)
        }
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

        return try decoder.decode([Change].self, from: data).compactMap { change in
            guard let entry = change.release(for: engine), seen.insert(entry.formula).inserted else { return nil }
            return entry
        }
    }
}
