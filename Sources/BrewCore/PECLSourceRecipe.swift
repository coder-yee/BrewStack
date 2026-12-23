import Foundation

extension Brew {
    private static let yamlBuilders: Set<String> = ["autoconf", "automake", "libtool"]
    static let yamlRecipeName = "dbbrew-libyaml@0.2.7"

    // A normal install remains preferable. This fallback is intentionally
    // restricted to pinned sources and never runs the upstream Ruby recipe.
    func peclSourceRecipe(_ name: String, upgrades: [String]) async throws -> LocalRecipe? {
        guard !upgrades.isEmpty else { return nil }
        if name == "imagemagick" {
            try ensureNewNames([name, Self.magickRecipeName])
            return try magickSource()
        }
        guard name == "libyaml", Set(upgrades).isSubset(of: Self.yamlBuilders),
              let tools = yamlBuildTools else { return nil }
        try ensureNewNames([name, Self.yamlRecipeName])
        let info = try await readMetadata(["info", "--json=v2", "--formula", name], dependencyCheck: true)
        try Task.checkCancellation()
        return try Self.yamlSource(info, tools: tools)
    }

    var yamlBuildTools: [String: URL]? {
        let fm = FileManager.default
        var result = [String: URL]()
        let requirements: [(String, [String], [String])] = [
            ("autoconf", ["autoreconf", "autoconf", "autoheader", "autom4te"], ["share/autoconf/autom4te.cfg"]),
            ("automake", ["automake", "aclocal"], []),
            ("libtool", ["glibtool", "glibtoolize"], ["share/aclocal/libtool.m4"])
        ]
        for (rack, bins, data) in requirements {
            let programs = bins.map { "bin/" + $0 }
            guard let keg = library(rack, series: nil, files: programs + data),
                  programs.allSatisfy({ fm.isExecutableFile(atPath: keg.appendingPathComponent($0).path) }) else { return nil }
            result[rack] = keg
        }
        return result
    }

    static func yamlSource(_ data: Data, tools: [String: URL]) throws -> LocalRecipe {
        let error = Problem(tr("无法验证 libyaml 的官方源码、构建依赖或本机工具，已停止安装。",
                               "Could not verify the official libyaml source, dependencies or local build tools."))
        let url = "https://github.com/yaml/libyaml/archive/refs/tags/0.2.7.tar.gz"
        let hash = "7f76964485c67dc4e1537fdfd4ad5c8772bcef501c5451b617e43f831034994e"
        let empty = ["dependencies", "optional_dependencies", "recommended_dependencies",
                     "test_dependencies", "uses_from_macos", "requirements", "patches"]
        guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = envelope["formulae"] as? [[String: Any]], rows.count == 1, let row = rows.first,
              row["name"] as? String == "libyaml", row["full_name"] as? String == "libyaml",
              row["tap"] as? String == "homebrew/core", row["disabled"] as? Bool == false,
              row["revision"] as? Int == 0,
              (row["versions"] as? [String: Any])?["stable"] as? String == "0.2.7",
              let source = (row["urls"] as? [String: Any])?["stable"] as? [String: Any],
              source["url"] as? String == url, source["checksum"] as? String == hash,
              let build = row["build_dependencies"] as? [String],
              build.count == yamlBuilders.count, Set(build) == yamlBuilders,
              empty.allSatisfy({ (row[$0] as? [Any])?.isEmpty == true }),
              Set(tools.keys) == yamlBuilders, let libtool = tools["libtool"],
              tools.allSatisfy({ rack, dir in
                  dir.isFileURL && dir.path.wholeMatch(of: #/(?:/[A-Za-z0-9@_+.-]+)+/#) != nil &&
                  dir.standardizedFileURL.path == dir.path &&
                  dir.deletingLastPathComponent().lastPathComponent == rack &&
                  dir.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "Cellar"
              }) else { throw error }

        // The release tarball uses autoreconf. Reuse the exact, verified
        // kegs inside install, after Homebrew has initialized superenv.
        let paths = tools.values.map { $0.path + "/bin" }.sorted().joined(separator: " ")
        let ruby = #"""
        class DbbrewLibyamlAT027 < Formula
          homepage "https://github.com/yaml/libyaml"
          url "\#(url)"
          version "0.2.7"
          sha256 "\#(hash)"
          license "MIT"
          keg_only "for DB Brew Server's PHP extensions"

          def install
            %w[\#(paths)].each { |path| ENV.prepend_path "PATH", path }
            ENV["LIBTOOLIZE"] = "\#(libtool.path)/bin/glibtoolize"
            ENV.prepend_path "ACLOCAL_PATH", "\#(libtool.path)/share/aclocal"
            system "./bootstrap"
            system "./configure", "--disable-dependency-tracking", "--prefix=#{prefix}"
            system "make", "install"
          end
        end

        """#
        return LocalRecipe(package: "libyaml", name: yamlRecipeName, version: "0.2.7", ruby: ruby)
    }
}
