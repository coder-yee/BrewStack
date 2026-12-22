import Foundation

/// A versioned copy of one official core formula for the managed versions tap.
struct HistoricalFormula {
    static let maxBytes = 256 * 1024
    let engine: Engine
    let version: String
    let name: String

    init(_ name: String) throws {
        guard let ref = Brew.Formula(name), ref.tap == nil, let version = ref.exactVersion,
              let engine = Engine(rawValue: ref.family), engine != .mongodb else {
            throw Problem(tr("无法验证历史版本。", "Invalid historical version."))
        }
        self.name = name
        self.engine = engine
        self.version = version
    }

    var invalid: Problem {
        Problem(tr("无法验证 \(name) 的历史配方，安装已停止。未覆盖已有文件。",
                   "Could not verify the historical formula for \(name). Installation stopped. Existing files were preserved."))
    }

    /// Retain the source checksum and build instructions. Bottles belong to the
    /// original name, so they cannot be reused for this versioned formula.
    func formula(_ data: Data, cached: Bool = false) throws -> Data {
        guard data.count <= Self.maxBytes, !data.contains(0),
              let source = String(data: data, encoding: .utf8) else { throw invalid }
        var lines = source.components(separatedBy: "\n")
        let base = engine.rawValue.capitalized
        let versioned = base + "AT" + version.replacingOccurrences(of: ".", with: "")
        let classes = lines.indices.filter { lines[$0].hasPrefix("class ") }
        guard classes.count == 1, let index = classes.first,
              lines[index] == "class \(cached ? versioned : base) < Formula",
              let url = lines.first(where: { $0.hasPrefix("  url ") }),
              let match = url.wholeMatch(of: #/  url "(https://[^"\s]+)"/#),
              let archive = URL(string: String(match.1))?.lastPathComponent,
              let release = archive.firstMatch(of: #/(?:^|[-_v])([0-9]+(?:\.[0-9]+){2,3})(?:\.tar\.(?:gz|xz|bz2|zst)|\.tgz|\.zip)$/#),
              release.1 == version,
              let checksum = lines.first(where: { $0.hasPrefix("  sha256 ") }),
              checksum.wholeMatch(of: #/  sha256 "[0-9a-fA-F]{64}"/#) != nil,
              lines.filter({ $0.hasPrefix("  version ") }).allSatisfy({ $0 == "  version \"\(version)\"" }),
              !lines.contains(where: { $0.contains("HOMEBREW_REPOSITORY") || $0.contains("tap.path/") })
        else { throw invalid }

        lines[index] = "class \(versioned) < Formula"
        if let start = lines.firstIndex(of: "  bottle do") {
            guard !cached, let end = lines[start...].firstIndex(of: "  end") else { throw invalid }
            lines.removeSubrange(start...end)
        }
        guard !lines.contains(where: { $0.hasPrefix("  bottle ") }),
              lines.contains("end") else { throw invalid }
        let result = Data(lines.joined(separator: "\n").utf8)
        guard result.count <= Self.maxBytes else { throw invalid }
        return result
    }
}

extension Runner {
    func prepareHistory(_ name: String, log: URL, brew: Brew, progress: ((String) -> Void)?) async throws {
        let request = try HistoricalFormula(name)
        try brew.ensureNewNames([name])
        let fm = FileManager.default
        let tap = tapLocation("versions", brew: brew)
        let filename = name + ".rb"
        if fm.fileExists(atPath: tap.path) {
            let directory = try await localTap("versions", log: log, brew: brew)
            let file = directory.appendingPathComponent(filename)
            guard (try? fm.destinationOfSymbolicLink(atPath: file.path)) == nil else { throw request.invalid }
            if fm.fileExists(atPath: file.path) {
                let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard info.isRegularFile == true, let size = info.fileSize, size <= HistoricalFormula.maxBytes,
                      file.resolvingSymlinksInPath().path == file.path else { throw request.invalid }
                _ = try request.formula(Data(contentsOf: file), cached: true)
                return
            }
        }

        progress?(tr("正在获取 \(name) 的单个配方…", "Fetching the formula for \(name)…"))
        let source: Data
        do {
            source = try await RemoteVersions.historicalSource(for: request.engine, version: request.version,
                                                              network: brew.network, curl: historyCurl)
        } catch let problem as Problem {
            throw problem
        } catch {
            try Task.checkCancellation()
            throw Problem(tr("无法从 GitHub 获取 \(name) 的配方。请检查网络、代理或稍后重试。",
                             "Could not fetch the formula for \(name) from GitHub. Check the network or proxy, or try again later."))
        }
        let bytes = try request.formula(source)
        try Task.checkCancellation()
        try brew.ensureNewNames([name])
        let directory = try await localTap("versions", log: log, brew: brew)
        try Task.checkCancellation()
        try bytes.write(to: directory.appendingPathComponent(filename), options: .withoutOverwriting)
        progress?(tr("正在安装 \(name)…", "Installing \(name)…"))
    }
}
