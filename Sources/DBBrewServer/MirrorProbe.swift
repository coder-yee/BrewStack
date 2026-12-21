import Foundation

/// Read two small prefixes through the same proxy as an installation. Nothing
/// here runs Homebrew, updates the API cache or selects a mirror.
struct MirrorProbe: Sendable {
    struct Request: Equatable, Sendable {
        let mirrors: [BrewMirror]
        let proxy: BrewProxy
        let refresh: Int
    }

    struct Result: Equatable, Sendable {
        let api: Bool
        let bottle: Bool
        let milliseconds: Int
        var available: Bool { api && bottle }
    }

    static func sorted(_ mirrors: [BrewMirror], by results: [String: Result]) -> [BrewMirror] {
        func rank(_ mirror: BrewMirror) -> Int {
            guard let result = results[mirror.id], result.available else { return .max }
            return result.milliseconds
        }
        // Swift's stable sort preserves the user's order for ties and failed checks.
        return mirrors.sorted { rank($0) < rank($1) }
    }

    enum Resource: Sendable {
        case api, bottle

        // mkcert 1.4.4 is available on both supported architectures. Homebrew
        // uses OCI blobs for GHCR but flat bottle names for conventional mirrors.
        #if arch(arm64)
        static let tag = "arm64_ventura"
        static let digest = "af89337b73c8d4bb20c0cdfeeaccc17b620d8badf39edfb06a8fb191ec328c36"
        #else
        static let tag = "ventura"
        static let digest = "3bf38fc51225b8042bb2b7274dbf3c1deef6fc0a3db2886c9ab4fe6a8105b851"
        #endif

        func arguments(for mirror: BrewMirror, proxy: String?) -> [String] {
            let address: String
            var arguments = ["-q", "--fail", "--silent", "--globoff", "--location", "--max-redirs", "4",
                             "--connect-timeout", "3", "--max-time", "8", "--range", "0-127",
                             "--max-filesize", "128", "--write-out", "%{http_code}",
                             "--proxy", proxy ?? "", "--noproxy", proxy == nil ? "*" : ""]
            switch self {
            case .api:
                address = (mirror.apiURL ?? "https://formulae.brew.sh/api") + "/formula.jws.json"
            case .bottle:
                if mirror.id == "default" {
                    address = "https://ghcr.io/v2/homebrew/core/mkcert/blobs/sha256:" + Self.digest
                    // Homebrew's anonymous public registry token, never sent to a custom mirror.
                    arguments += ["--header", "Authorization: Bearer QQ=="]
                } else {
                    address = mirror.bottles + "/mkcert-1.4.4.\(Self.tag).bottle.tar.gz"
                }
            }
            let protocols = address.lowercased().hasPrefix("http://") ? "=http,https" : "=https"
            return arguments + ["--proto", protocols, "--proto-redir", protocols, "--url", address]
        }

        func accepts(_ data: Data) -> Bool {
            // A redirect to a login page, challenge or directory often returns 200.
            guard data.count == 131, data.suffix(3).elementsEqual("206".utf8) else { return false }
            let body = data.prefix(128)
            switch self {
            case .api:
                let text = String(decoding: body, as: UTF8.self)
                return text.hasPrefix(#"{"payload":"["#) && text.contains(#"\"name\""#)
            case .bottle:
                return body.starts(with: [0x1f, 0x8b, 0x08, 0x08])
                    && body.dropFirst(10).starts(with: "mkcert-bottle.tar\0".utf8)
            }
        }
    }

    let curl: URL
    init(curl: URL = URL(fileURLWithPath: "/usr/bin/curl")) { self.curl = curl }

    @MainActor func check(_ request: Request, update: @MainActor @Sendable (String, Result) -> Void) async throws {
        let proxy = try request.proxy.normalized.endpoint()
        try await withThrowingTaskGroup(of: (String, Result).self) { group in
            // Bound the number of child processes even with many user-defined mirrors.
            var pending = request.mirrors.makeIterator()
            for _ in 0..<6 {
                guard let mirror = pending.next() else { break }
                group.addTask { try await measure(mirror, proxy: proxy) }
            }
            while let (id, result) = try await group.next() {
                try Task.checkCancellation()
                update(id, result)
                if let next = pending.next() {
                    group.addTask { try await measure(next, proxy: proxy) }
                }
            }
        }
    }

    private func measure(_ mirror: BrewMirror, proxy: String?) async throws -> (String, Result) {
        let start = DispatchTime.now().uptimeNanoseconds
        async let api = probe(.api, mirror: mirror, proxy: proxy)
        async let bottle = probe(.bottle, mirror: mirror, proxy: proxy)
        let (hasAPI, hasBottle) = try await (api, bottle)
        let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        return (mirror.id, Result(api: hasAPI, bottle: hasBottle, milliseconds: max(1, Int(elapsed))))
    }

    private func probe(_ resource: Resource, mirror: BrewMirror, proxy: String?) async throws -> Bool {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = curl
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.arguments = resource.arguments(for: mirror, proxy: proxy)
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        do { try process.run() } catch { return false }
        defer { if process.isRunning { process.terminate() } }
        let deadline = DispatchTime.now() + .seconds(9)
        while process.isRunning {
            guard DispatchTime.now() < deadline else { return false }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try Task.checkCancellation()
        guard process.terminationStatus == 0,
              let data = try? output.fileHandleForReading.read(upToCount: 132) else { return false }
        return resource.accepts(data)
    }
}
