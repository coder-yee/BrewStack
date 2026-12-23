import CryptoKit
import Darwin
import Foundation

/// Snapshot of the exact installation approved in the PHP manager. The site
/// selector's display alias (e.g. "php") is never used as an uninstall target.
public struct PHPRemoval: Equatable, Sendable {
    public let prefix: URL
    public let version: String
    fileprivate let formula: String
    private let receipt: Data
    private let folders: [URL]
    private let recipe: URL?
    private let recipeBytes: Data?

    private static func file(_ url: URL) -> Data? {
        guard url.resolvingSymlinksInPath().path == url.path,
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size > 0, size <= 2_097_152 else { return nil }
        return try? Data(contentsOf: url)
    }

    // lstat each component, including dangling symlinks and missing leaves.
    private static func safe(_ directory: URL, below base: URL) -> Bool {
        var path = base
        guard directory.path.hasPrefix(base.path + "/") else { return false }
        for name in directory.pathComponents.dropFirst(base.pathComponents.count) {
            path.appendPathComponent(name)
            var info = stat()
            if lstat(path.path, &info) != 0 { return errno == ENOENT }
            guard info.st_mode & S_IFMT == S_IFDIR else { return false }
        }
        return true
    }

    private static func proof(_ prefix: URL, receipt: Data) -> Data {
        Data(SHA256.hash(data: Data(prefix.path.utf8) + receipt))
    }

    // A stock or third-party receipt alone does not say who installed it.
    // Record only a new, explicitly requested keg, never an existing selection.
    public static func recordInstall(_ command: Command, prefix: URL, root: URL) throws {
        let rack = prefix.deletingLastPathComponent().lastPathComponent
        guard command.recipe == nil, command.historicalFormula == nil, command.arguments.first == "install",
              let name = command.arguments.last, let request = Brew.Formula(name), request.family == "php",
              request.name == rack, let receipt = file(prefix.appendingPathComponent("INSTALL_RECEIPT.json")) else { return }
        let base = root.resolvingSymlinksInPath()
        let folder = PHPProfile(root: base, prefix: prefix).folder
        guard safe(folder, below: base) else { throw unsafe }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try proof(prefix, receipt: receipt).write(to: folder.appendingPathComponent(".dbbrew-installed"), options: .atomic)
    }

    public init?(prefix: URL, root: URL, brew: Brew) {
        let rack = prefix.deletingLastPathComponent()
        let name = rack.lastPathComponent
        let version = String(prefix.lastPathComponent.prefix { $0 != "_" })
        let cellar = brew.prefix.resolvingSymlinksInPath().appendingPathComponent("Cellar")
        guard Brew.Formula("php@" + version)?.exactVersion == version,
              prefix.lastPathComponent.wholeMatch(of: #/[0-9]+\.[0-9]+\.[0-9]+(?:_[0-9]+)?/#) != nil,
              rack.deletingLastPathComponent().path == cellar.path,
              prefix.resolvingSymlinksInPath().path == prefix.path,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: rack.path),
              entries.filter({ $0 != ".DS_Store" }) == [prefix.lastPathComponent],
              let receipt = Self.file(prefix.appendingPathComponent("INSTALL_RECEIPT.json")),
              let record = try? JSONSerialization.jsonObject(with: receipt) as? [String: Any],
              let source = record["source"] as? [String: Any], let tap = source["tap"] as? String else { return nil }

        // A stale opt or linked-keg pointer must not redirect Homebrew.
        for directory in ["opt", "var/homebrew/linked"] {
            let link = brew.prefix.appendingPathComponent(directory).appendingPathComponent(name)
            var info = stat()
            if lstat(link.path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFLNK,
                      link.resolvingSymlinksInPath().path == prefix.path else { return nil }
            } else if errno != ENOENT { return nil }
        }

        let base = root.resolvingSymlinksInPath()
        let profile = PHPProfile(root: base, prefix: prefix).folder
        let runtime = base.appendingPathComponent("Run/PHP/\(name)/\(prefix.lastPathComponent)")
        guard Self.safe(profile, below: base), Self.safe(runtime, below: base),
              (try? ServiceGuard.isDraining(log: runtime.appendingPathComponent("service.log"))) == false else { return nil }

        if tap == "dbbrew/local" || tap == "dbbrew/versions" {
            let local = tap == "dbbrew/local"
            guard name == (local ? "dbbrew-php@" : "php@") + version else { return nil }
            let directory = brew.tapLocation(local ? "local" : "versions")
            let formula = directory.appendingPathComponent("Formula/\(name).rb")
            guard Self.file(directory.appendingPathComponent(".dbbrew-managed")) == Data("DB Brew Server\n".utf8),
                  let bytes = Self.file(formula), bytes == Self.file(prefix.appendingPathComponent(".brew/\(name).rb"))
            else { return nil }
            recipe = formula
            recipeBytes = bytes
        } else {
            guard let ref = Brew.Formula(tap + "/" + name), ref.family == "php", ref.accepts(version),
                  Self.file(profile.appendingPathComponent(".dbbrew-installed")) == Self.proof(prefix, receipt: receipt)
            else { return nil }
            recipe = nil
            recipeBytes = nil
        }
        self.formula = tap + "/" + name
        self.receipt = receipt
        self.prefix = prefix
        self.version = version
        folders = [profile, runtime]
    }

    private static var unsafe: Problem {
        Problem(tr("无法安全确认 PHP 目录，已停止操作。", "Cannot safely verify the PHP directories. Stopped."))
    }

    // Never recursively delete an installation rack. Homebrew owns the keg;
    // remove only Finder metadata and empty parents after Brew has finished.
    private static func prune(_ directory: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        guard directory.resolvingSymlinksInPath().path == directory.path else { throw unsafe }
        let entries = try fm.contentsOfDirectory(atPath: directory.path)
        if entries == [".DS_Store"] {
            let metadata = directory.appendingPathComponent(".DS_Store")
            guard unlink(metadata.path) == 0 else { throw unsafe }
        }
        if rmdir(directory.path) != 0 && errno != ENOTEMPTY && errno != ENOENT { throw unsafe }
    }

    fileprivate func finish(root: URL) throws {
        let fm = FileManager.default
        let rack = prefix.deletingLastPathComponent()
        var info = stat()
        guard rack.resolvingSymlinksInPath().path == rack.path,
              lstat(prefix.path, &info) != 0, errno == ENOENT else {
            throw Problem(tr("Homebrew 尚未移除所选 PHP，已保留配置和扩展。",
                             "Homebrew did not remove this PHP installation. Settings and extensions were retained."))
        }
        for folder in folders {
            guard Self.safe(folder, below: root.resolvingSymlinksInPath()) else { throw Self.unsafe }
            if fm.fileExists(atPath: folder.path) { try fm.removeItem(at: folder) }
            try Self.prune(folder.deletingLastPathComponent())
        }
        if let recipe, let recipeBytes, Self.file(recipe) == recipeBytes {
            try fm.removeItem(at: recipe)
        }
        try Self.prune(rack)
    }
}

extension Runner {
    public func uninstallPHP(_ plan: PHPRemoval, root: URL, brew: Brew, log: URL) async throws {
        guard PHPRemoval(prefix: plan.prefix, root: root, brew: brew) == plan else {
            throw Problem(tr("PHP 安装或运行状态已变化，请刷新后再试。", "PHP installation or status changed. Refresh and retry."))
        }
        let command = Command(brew.executable, ["uninstall", "--formula", plan.formula])
        try await execute(command, log: log, brew: brew, label: "brew " + command.arguments.joined(separator: " "))
        try plan.finish(root: root)
    }
}
