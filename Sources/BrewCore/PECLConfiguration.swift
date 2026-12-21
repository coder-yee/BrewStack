import Foundation

/// Only tagged directives belong to the extension manager. Hand-written
/// directives and conf.d are preserved across installs and switches.
public struct PECLConfiguration {
    public struct Entry: Identifiable, Equatable, Sendable {
        public let package: String
        public let version: String
        public let enabled: Bool
        public let files: [URL]
        public var id: String { package.lowercased() }
    }

    private struct Directive {
        let package: String
        let version: String
        let file: URL
        let enabled: Bool
        let line: String

        init?(_ text: String) {
            guard let match = text.wholeMatch(of: #/[ \t]*(;?)[ \t]*((?:zend_)?extension[ \t]*=[ \t]*"([^"]+)"[ \t]*; DB Brew PECL ([A-Za-z0-9_-]+) ([A-Za-z0-9._+-]+))[ \t]*/#) else { return nil }
            package = String(match.4)
            version = String(match.5)
            file = URL(fileURLWithPath: String(match.3))
            enabled = match.1.isEmpty
            line = String(match.2)
        }
    }

    private let lines: [String]
    private let newline: String

    public init(_ text: String) {
        newline = text.contains("\r\n") ? "\r\n" : "\n"
        lines = text.components(separatedBy: newline)
    }

    public var entries: [Entry] {
        Dictionary(grouping: lines.compactMap(Directive.init), by: { $0.package.lowercased() })
            .compactMap { _, values in
                guard let first = values.first else { return nil }
                return Entry(package: first.package, version: first.version,
                             enabled: values.allSatisfy(\.enabled), files: values.map(\.file))
            }.sorted { $0.id < $1.id }
    }

    public func setting(_ package: String, enabled: Bool) throws -> String {
        var found = false
        let result = lines.map { line -> String in
            guard let directive = Directive(line),
                  directive.package.caseInsensitiveCompare(package) == .orderedSame else { return line }
            found = true
            return (enabled ? "" : ";") + directive.line
        }
        guard found else { throw Problem(tr("请刷新扩展列表。", "Refresh the extension list.")) }
        return result.joined(separator: newline)
    }

    /// An upgrade may introduce a prerequisite that was installed later in
    /// the same transaction. Move only our own directives, preserving comments.
    public func ordering(_ requirements: [PECLRequirement], before package: String) -> String {
        let key = PECLDependencyGraph.moduleKey
        let names = Set(requirements.filter { !$0.conflicting }.map { key($0.package ?? $0.name) })
        let marker = lines.firstIndex { line in
            Directive(line)?.package.caseInsensitiveCompare(package) == .orderedSame
        }
        guard let marker, !names.isEmpty else { return lines.joined(separator: newline) }
        var before: [String] = [], after: [String] = []
        for line in lines[marker...] {
            if let entry = Directive(line), entry.enabled,
               names.contains(key(entry.package)) || names.contains(key(entry.file.deletingPathExtension().lastPathComponent)) {
                before.append(line)
            } else { after.append(line) }
        }
        return (Array(lines[..<marker]) + before + after).joined(separator: newline)
    }

    public func installing(package: String, version: String, modules: [(file: URL, isZend: Bool)]) throws -> String {
        guard !modules.isEmpty, package.wholeMatch(of: #/[A-Za-z0-9_-]+/#) != nil,
              version.wholeMatch(of: #/[A-Za-z0-9._+-]+/#) != nil else {
            throw Problem(tr("扩展名称或版本无效。", "Invalid package name or version."))
        }
        let additions = try modules.map { file, isZend in
            let path = file.path
            guard file.isFileURL, file.pathExtension == "so", !path.contains("$" + "{"),
                  path.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "\"\\"))) == nil else {
                throw Problem(tr("扩展文件路径无效。", "Invalid extension path."))
            }
            return (isZend ? "zend_extension" : "extension") + "=\"\(path)\" ; DB Brew PECL \(package) \(version)"
        }
        // Keep ordering when upgrading an extension that others depend on.
        var result: [String] = []
        var inserted = false
        for line in lines {
            if let directive = Directive(line), directive.package.caseInsensitiveCompare(package) == .orderedSame {
                if !inserted { result += additions; inserted = true }
            } else { result.append(line) }
        }
        if !inserted {
            let index = result.firstIndex { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces).lowercased()
                return trimmed.hasPrefix("[path=") || trimmed.hasPrefix("[host=")
            } ?? (result.last == "" ? result.count - 1 : result.count)
            result.insert(contentsOf: additions, at: index)
        }
        if result.last != "" { result.append("") }
        return result.joined(separator: newline)
    }
}
