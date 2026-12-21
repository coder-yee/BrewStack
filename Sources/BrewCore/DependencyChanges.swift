import Foundation

/// Only accepts the dependency sections of a single formula's --only-dependencies dry run.
struct DependencyChanges: Equatable, Sendable {
    let installs: [String]
    let upgrades: [String]

    static func parse(_ text: String, for formula: String) throws -> DependencyChanges {
        let invalid = Problem(tr("无法确认 \(formula) 的 Homebrew 依赖计划，请检查输出后重试。",
                                 "Could not verify the Homebrew dependency plan for \(formula). Check the output and try again."))
        let package = #/(?:[a-z0-9][a-z0-9_.-]*/[a-z0-9][a-z0-9_.-]*/)?[a-z0-9][a-z0-9+_.-]*(?:@[0-9]+(?:\.[0-9]+)*)?/#
        func valid(_ name: String) -> Bool {
            !name.contains("..") && name.wholeMatch(of: package) != nil
        }
        guard valid(formula), let shortName = formula.split(separator: "/").last else { throw invalid }

        let header = #/==> Would (install|upgrade) (?:([1-9][0-9]*) )?(dependency|dependencies) for ([^:\s]+):/#
        // Some versions fetch bottle manifests even for a dependency-only dry run.
        // Ignore only known download notices. Every actual plan must still parse.
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { line in
                !line.isEmpty && line != "Trying a mirror..." && !line.hasPrefix("==> Downloading https://")
                    && !line.hasPrefix("Already downloaded: /") && !line.hasPrefix("==> Already downloaded: /")
            }
        var sections = [String: [String]]()
        var seen = Set<String>()
        var i = 0
        while i < lines.count {
            guard let match = lines[i].wholeMatch(of: header),
                  match.4 == shortName || match.4 == formula else { throw invalid }
            let action = String(match.1)
            guard sections[action] == nil else { throw invalid }
            var count: Int?
            if let digits = match.2 {
                guard let number = Int(digits), (number == 1) == (match.3 == "dependency") else { throw invalid }
                count = number
            }
            i += 1
            var names = [String]()
            while i < lines.count && !lines[i].hasPrefix("==>") {
                let line = lines[i]
                // Old brew releases group names. Without a count, require an
                // explicit delimiter to avoid treating prose as a list of names.
                let group: [String]
                if line.contains(",") {
                    group = line.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                } else if count != nil || line.contains("  ") || line.contains("\t") {
                    group = line.split(whereSeparator: \.isWhitespace).map(String.init)
                } else {
                    group = [line]
                }
                for name in group {
                    guard valid(name), let key = name.split(separator: "/").last, key != shortName,
                          seen.insert(String(key)).inserted else { throw invalid }
                    names.append(name)
                }
                i += 1
            }
            guard !names.isEmpty, count == nil || names.count == count else { throw invalid }
            sections[action] = names
        }
        return DependencyChanges(installs: sections["install"] ?? [], upgrades: sections["upgrade"] ?? [])
    }
}
