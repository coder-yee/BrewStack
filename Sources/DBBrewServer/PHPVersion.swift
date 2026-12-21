import Foundation
import BrewCore

struct PHPVersion: Identifiable, Equatable {
    let formula: String
    let prefix: URL
    var id: URL { prefix }
    var version: String {
        let value = String(prefix.lastPathComponent.prefix { $0 != "_" })
        return value.first?.isNumber == true ? value : formula
    }
    var title: String { "PHP " + version }

    static func pin(_ name: String, at url: URL) -> String? {
        guard Brew.family(name) == "php" else { return nil }
        let version = url.lastPathComponent.prefix { $0 != "_" }
        guard version.split(separator: ".").count == 3 else { return nil }
        let pin = (name.lastIndex(of: "/").map { String(name[...$0]) } ?? "") + "php@" + version
        return Brew.family(pin) == "php" ? pin : nil
    }

    static func installEntries(_ catalog: VersionCatalog, paths: [String: URL], query: String) -> [VersionEntry] {
        var versions = catalog
        // An installed unversioned formula can mask a newer patch from brew info.
        // Request the exact release in that case so installation can coexist.
        let installed = installed(in: paths)
        versions.available = catalog.available.map { entry in
            guard !entry.formula.contains("/"), let version = entry.version,
                  version.split(separator: ".").count == 3, Brew.family("php@" + version) == "php",
                  installed.contains(where: { local in
                      guard !local.formula.contains("/") else { return false }
                      return entry.formula == "php" || ("php@" + local.version).hasPrefix(entry.formula + ".")
                  }) else { return entry }
            return VersionEntry(formula: "php@" + version, version: version)
        }
        let entries = versions.entries(for: .php, installed: paths, selected: "", query: query)
        var seen = Set<URL>()
        let local = entries.filter { entry in
            guard let prefix = paths[entry.formula] else { return false }
            return seen.insert(prefix).inserted
        }
        // The default formula can lag an exact release. Order all available patches together.
        return local + VersionEntry.sorted(entries.filter { paths[$0.formula] == nil })
    }

    static func installed(in paths: [String: URL]) -> [Self] {
        var seen = Set<URL>()
        return paths.compactMap { name, prefix in
            Brew.family(name) == "php" ? Self(formula: name, prefix: prefix) : nil
        }.sorted { a, b in
            if a.version != b.version { return a.version.compare(b.version, options: .numeric) == .orderedDescending }
            let aPinned = a.formula == pin(a.formula, at: a.prefix)
            let bPinned = b.formula == pin(b.formula, at: b.prefix)
            if aPinned != bPinned { return aPinned }
            return a.formula < b.formula
        }.filter { seen.insert($0.prefix).inserted }
    }
}
