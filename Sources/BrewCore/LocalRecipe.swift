import Foundation

/// A local, versioned Homebrew formula built only after an explicit install.
struct LocalRecipe: Equatable, Sendable {
    let package: String
    let name: String
    let version: String
    let ruby: String
}

/// Source-only recipes for the Memcached and libevent dependency chain.
extension LocalRecipe {
    private struct Info: Decodable {
        struct Formula: Decodable {
            struct Versions: Decodable { let stable: String }
            struct URLs: Decodable {
                struct Source: Decodable { let url, checksum: String }
                let stable: Source
            }
            let name, tap: String
            let fullName: String?
            let disabled: Bool
            let versions: Versions
            let urls: URLs
            let dependencies, buildDependencies: [String]
            let optionalDependencies, recommendedDependencies, testDependencies, usesFromMacos: [String]?
        }
        let formulae: [Formula]
    }

    static func make(package: String, info: Data, openssl: URL, pkgconf: URL, libevent: URL?) throws -> LocalRecipe {
        let invalid = Problem(tr("无法验证 Memcached 或 libevent 的官方源码和依赖，已停止生成配方。",
                                 "Could not verify the official Memcached or libevent source and dependencies. No formula was generated."))
        let cache = package == "memcached"
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard cache || package == "libevent",
              let metadata = try? decoder.decode(Info.self, from: info) else { throw invalid }
        let matches = metadata.formulae.filter { $0.name == package }
        guard matches.count == 1, let formula = matches.first,
              formula.tap == "homebrew/core", !formula.disabled,
              formula.fullName == nil || formula.fullName == package || formula.fullName == "homebrew/core/\(package)",
              Set(formula.dependencies) == (cache ? ["libevent", "openssl@4"] : ["openssl@4"]),
              formula.buildDependencies == ["pkgconf"],
              [formula.optionalDependencies, formula.recommendedDependencies, formula.testDependencies,
               formula.usesFromMacos].allSatisfy({ $0?.isEmpty != false }) else { throw invalid }

        let version = formula.versions.stable
        let source = formula.urls.stable
        guard version.wholeMatch(of: #/[12]\.(?:0|[1-9][0-9]{0,4})\.(?:0|[1-9][0-9]{0,4})/#) != nil,
              version.hasPrefix(cache ? "1." : "2."),
              source.checksum.wholeMatch(of: #/[0-9a-fA-F]{64}/#) != nil else { throw invalid }
        let url = cache
            ? "https://www.memcached.org/files/memcached-\(version).tar.gz"
            : "https://github.com/libevent/libevent/releases/download/release-\(version)-stable/libevent-\(version)-stable.tar.gz"
        guard source.url == url else { throw invalid }

        let sslPath = try kegPath(openssl)
        let toolPath = try kegPath(pkgconf)
        var libraries = [sslPath]
        var configure = #""--enable-openssl""#
        if cache {
            let eventPath = try kegPath(libevent)
            libraries.append(eventPath)
            configure = #""--disable-coverage", "--enable-tls", "--with-libevent=\#(eventPath)""#
        }

        // Formulary.class_s capitalizes after hyphens, removes version dots
        // and replaces the @ before the first digit with AT.
        let className = "Dbbrew\(package.capitalized)AT\(version.replacingOccurrences(of: ".", with: ""))"
        let homepage = cache ? "https://memcached.org/" : "https://libevent.org/"
        // Set these inside install, after superenv has reset the search paths.
        // Its compiler shims derive -I and -L from HOMEBREW_*_PATHS.
        let ruby = #"""
        class \#(className) < Formula
          homepage "\#(homepage)"
          url "\#(url)"
          version "\#(version)"
          sha256 "\#(source.checksum.lowercased())"
          keg_only "for DB Brew Server's local services"

          def install
            ENV.prepend_path "PATH", "\#(toolPath)/bin"
            ENV["PKG_CONFIG"] = "\#(toolPath)/bin/pkg-config"
            %w[\#(libraries.joined(separator: " "))].each do |keg|
              ENV.prepend_path "PKG_CONFIG_PATH", "#{keg}/lib/pkgconfig"
              ENV.prepend_path "HOMEBREW_INCLUDE_PATHS", "#{keg}/include"
              ENV.prepend_path "HOMEBREW_LIBRARY_PATHS", "#{keg}/lib"
              ENV.append "CPPFLAGS", "-I#{keg}/include"
              ENV.append "LDFLAGS", "-L#{keg}/lib"
            end
            system "./configure", \#(configure), *std_configure_args
            system "make", "install"
          end
        end

        """#
        return LocalRecipe(package: package, name: "dbbrew-\(package)@\(version)", version: version, ruby: ruby)
    }

    // Paths also enter Ruby %w literals, colon-separated environment variables
    // and compiler flags, so restrict them to ordinary local Homebrew paths.
    private static func kegPath(_ url: URL?) throws -> String {
        guard let url, url.isFileURL, url.baseURL == nil, url.host?.isEmpty != false,
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              url.path.wholeMatch(of: #/(?:/[A-Za-z0-9@_+.-]+)+/#) != nil,
              !url.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw Problem(tr("缺少有效的 Homebrew 依赖路径，已停止生成配方。",
                             "A valid local Homebrew dependency path is required to generate the formula."))
        }
        return url.path
    }
}

