import Foundation

/// Only verified source archives are used. Nothing executable is copied from
/// the upstream formula, including service configuration and install hooks.
private struct UnixSources: Decodable {
    struct Formula: Decodable {
        struct Versions: Decodable { let stable: String }
        struct URLs: Decodable {
            struct Archive: Decodable { let url, checksum: String }
            let stable: Archive
        }
        let name, tap: String
        let full_name: String?
        let disabled: Bool
        let versions: Versions
        let urls: URLs
    }
    let formulae: [Formula]

    static var invalid: Problem {
        Problem(tr("无法验证 Homebrew 官方稳定版源码地址或校验值，已停止本地构建。",
                   "Could not verify the official Homebrew stable source URL or checksum. Local build stopped."))
    }

    func source(_ name: String) throws -> Formula {
        let found = formulae.filter { $0.name == name }
        guard found.count == 1, let item = found.first, item.tap == "homebrew/core", !item.disabled,
              item.full_name == nil || item.full_name == name || item.full_name == "homebrew/core/\(name)",
              item.urls.stable.checksum.wholeMatch(of: #/[a-fA-F0-9]{64}/#) != nil else { throw Self.invalid }
        let v = item.versions.stable
        let url: String
        switch name {
        case "nginx":
            guard v.wholeMatch(of: #/1\.[0-9]{1,4}\.[0-9]{1,4}/#) != nil else { throw Self.invalid }
            url = "https://nginx.org/download/nginx-\(v).tar.gz"
        case "pcre2":
            guard v.wholeMatch(of: #/10\.[0-9]{1,4}/#) != nil else { throw Self.invalid }
            url = "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-\(v)/pcre2-\(v).tar.bz2"
        case "redis":
            guard v.wholeMatch(of: #/8\.[0-9]{1,4}\.[0-9]{1,4}/#) != nil else { throw Self.invalid }
            url = "https://download.redis.io/releases/redis-\(v).tar.gz"
        case "php":
            guard v.wholeMatch(of: #/8\.[0-9]{1,4}\.[0-9]{1,4}/#) != nil else { throw Self.invalid }
            url = "https://www.php.net/distributions/php-\(v).tar.xz"
        case "oniguruma":
            guard v.wholeMatch(of: #/6\.[0-9]{1,4}\.[0-9]{1,4}/#) != nil else { throw Self.invalid }
            url = "https://github.com/kkos/oniguruma/releases/download/v\(v)/onig-\(v).tar.gz"
        case "postgresql@19":
            guard v.wholeMatch(of: #/19\.[0-9]{1,4}/#) != nil else { throw Self.invalid }
            url = "https://ftp.postgresql.org/pub/source/v\(v)/postgresql-\(v).tar.bz2"
        default:
            throw Self.invalid
        }
        guard item.urls.stable.url == url else { throw Self.invalid }
        return item
    }
}

extension Brew {
    private func buildOpenSSL(legacyPHP: Bool = false) -> URL? {
        let files = ["include/openssl/ssl.h", "lib/libssl.dylib", "lib/libcrypto.dylib"]
        let ssl3 = library("openssl@3", series: "3", files: files)
        return legacyPHP ? ssl3 : ssl3 ?? library("openssl@4", series: "4", files: files)
    }

    private var buildPkgConfig: URL? {
        library("pkgconf", series: nil, files: ["bin/pkg-config"], executable: "bin/pkg-config")
    }

    func canBuildPHP(_ version: String) -> Bool {
        buildOpenSSL(legacyPHP: version == PHPRelease.legacyVersion) != nil && buildPkgConfig != nil
    }

    /// PHP publishes a checksum for each release, including superseded patches.
    /// These are source identifiers only. The archives are downloaded by Brew.
    func phpReleaseRecipe(_ version: String, sha256: String, format: PHPSourceArchive.Format = .xz) throws -> LocalRecipe {
        let php = UnixSources.Formula(name: "php", tap: "php.net", full_name: nil, disabled: false,
                                     versions: .init(stable: version),
                                     urls: .init(stable: .init(url: "https://www.php.net/distributions/php-\(version).tar.\(format.rawValue)",
                                                               checksum: sha256)))
        let onigVersion = PHPRelease.onigVersion
        let onig = UnixSources.Formula(name: "oniguruma", tap: "homebrew/core", full_name: nil, disabled: false,
                                      versions: .init(stable: onigVersion),
                                      urls: .init(stable: .init(
                                        url: "https://github.com/kkos/oniguruma/releases/download/v\(onigVersion)/onig-\(onigVersion).tar.gz",
                                        checksum: "2a5cfc5ae259e4e97f86b68dfffc152cdaffe94e2060b770cb827238d769fc05")))
        guard PHPRelease.valid(version), sha256.wholeMatch(of: #/[a-f0-9]{64}/#) != nil else { throw UnixSources.invalid }
        guard let recipe = try unixRecipe(package: "php", item: php, sources: UnixSources(formulae: [onig])) else {
            throw PHPRelease.missingTools(version)
        }
        return recipe
    }

    func unixRecipe(for name: String, info: Data) throws -> LocalRecipe? {
        guard ["nginx", "php", "redis", "postgresql", "postgresql@19"].contains(name) else { return nil }
        let package = name == "postgresql@19" ? "postgresql" : name
        guard let sources = try? JSONDecoder().decode(UnixSources.self, from: info) else { throw UnixSources.invalid }
        let item = try sources.source(package == "postgresql" ? "postgresql@19" : package)
        return try unixRecipe(package: package, item: item, sources: sources)
    }

    private func unixRecipe(package: String, item: UnixSources.Formula, sources: UnixSources) throws -> LocalRecipe? {
        let version = item.versions.stable
        let php74 = package == "php" && version == PHPRelease.legacyVersion
        guard let ssl = buildOpenSSL(legacyPHP: php74) else { return nil }
        var libraries = [ssl]
        let homepage: String
        let build: String
        var resource: UnixSources.Formula?
        switch package {
        case "nginx":
            homepage = "https://nginx.org/"
            resource = try sources.source("pcre2")
            // nginx builds PCRE2 statically from this source directory. Its
            // default HTTP modules include FastCGI, rewrite and proxying.
            build = #"""
            resource("pcre2").stage(buildpath/"pcre2")
            system "./configure", "--prefix=#{prefix}", "--sbin-path=#{bin}/nginx",
                   "--error-log-path=stderr", "--with-http_ssl_module", "--with-http_v2_module",
                   "--with-pcre=#{buildpath}/pcre2", "--with-pcre-jit",
                   "--with-cc-opt=-I#{ssl}/include", "--with-ld-opt=-L#{ssl}/lib"
            system "make"
            bin.install "objs/nginx"
            """#
        case "redis":
            homepage = "https://redis.io/"
            if let zstd = library("zstd", series: "1", files: ["include/zstd.h", "lib/libzstd.dylib"]) {
                libraries.append(zstd)
            }
            // Build just the database and its client. Redis Stack modules have
            // separate toolchains and are not needed to run redis-server.
            build = #"""
            system "make", "-C", "src", "redis-server", "redis-cli",
                   "MALLOC=libc", "BUILD_TLS=yes", "BUILD_WITH_MODULES=no",
                   "REDIS_CFLAGS=-I#{ssl}/include", "REDIS_LDFLAGS=-L#{ssl}/lib"
            bin.install "src/redis-server", "src/redis-cli"
            """#
        case "php":
            homepage = "https://www.php.net/"
            guard let pkgconf = buildPkgConfig else { return nil }
            let tool = try Self.buildPath(pkgconf)
            let hasOniguruma = sources.formulae.contains { $0.name == "oniguruma" }
            if hasOniguruma { resource = try sources.source("oniguruma") }
            // The Homebrew macOS superenv has pkg-config files for the SDK's
            // libxml2, SQLite, curl and zlib. Link the optional regex library
            // statically so it needs no separately installed keg.
            let onig = hasOniguruma ? #"""
            onig = buildpath/"onig"
            resource("oniguruma").stage do
              system "./configure", "--prefix=#{onig}", "--disable-shared", "--enable-static", "--with-pic"
              system "make", "install"
            end
            ENV.prepend_path "PKG_CONFIG_PATH", onig/"lib/pkgconfig"
            ENV.prepend_path "HOMEBREW_INCLUDE_PATHS", onig/"include"
            ENV.prepend_path "HOMEBREW_LIBRARY_PATHS", onig/"lib"
            """# : ""
            // OpenSSL 3 removed RSA_SSLV23_PADDING. Follow php-build's 7.4.33
            // compatibility guard, applied only to this verified source tree.
            let compatibility = php74 ? #"""
            inreplace "ext/openssl/openssl.c", /^.*REGISTER_LONG_CONSTANT\("OPENSSL_SSLV23_PADDING", RSA_SSLV23_PADDING, .*$/, "#ifdef RSA_SSLV23_PADDING\n\\0\n#endif"
            ENV.append "CFLAGS", "-std=gnu17 -Wno-incompatible-function-pointer-types"
            ENV.append "LDFLAGS", "-lresolv"

            """# : ""
            build = #"""
            ENV.prepend_path "PATH", "\#(tool)/bin"
            ENV["PKG_CONFIG"] = "\#(tool)/bin/pkg-config"
            \#(onig)
            sdk = ENV.fetch("HOMEBREW_SDKROOT")
            ENV.prepend_path "HOMEBREW_ISYSTEM_PATHS", "#{sdk}/usr/include/libxml2"
            ENV["LIBXML_CFLAGS"] = "-I#{sdk}/usr/include/libxml2"
            \#(compatibility)system "./configure", "--prefix=#{prefix}", "--with-config-file-path=#{prefix}/etc",
                   "--with-config-file-scan-dir=#{prefix}/etc/conf.d",
                   "--enable-fpm", "--enable-cli", "--disable-cgi", "--disable-phpdbg", "--without-pear",
                   "--with-openssl", "--with-curl", "--with-zlib", "--with-iconv=#{sdk}/usr", "--enable-sockets",
                   "--enable-mbstring", "\#(hasOniguruma ? "--enable-mbregex" : "--disable-mbregex")",
                   "--enable-shmop", "--enable-sysvsem", "--enable-sysvshm", "--enable-sysvmsg",
                   "--enable-calendar", "--enable-ftp", "--enable-soap", "--with-bz2=#{sdk}/usr",
                   "--enable-bcmath", "--enable-exif", "--enable-pcntl", "--with-mysqli=mysqlnd",
                   "--with-pdo-mysql=mysqlnd", "--with-sqlite3", "--with-pdo-sqlite"
            system "make"
            system "make", "install"
            """#
        case "postgresql":
            homepage = "https://www.postgresql.org/"
            // As in the core macOS formula, use the command line tools' bison
            // and flex. Avoid the ICU dependency by using libc locales.
            build = #"""
            ENV["BISON"] = "/usr/bin/bison"
            ENV["FLEX"] = "/usr/bin/flex"
            system "./configure", "--prefix=#{prefix}", "--without-icu", "--without-readline",
                   "--with-ssl=openssl", "--with-includes=#{ssl}/include", "--with-libraries=#{ssl}/lib"
            system "make"
            system "make", "install"
            """#
        default:
            return nil
        }
        let paths = try libraries.map(Self.buildPath)
        let formulaClass = "Dbbrew\(package.capitalized)AT\(version.replacingOccurrences(of: ".", with: ""))"
        let release = package == "php"
        let mainURL = release && item.urls.stable.url.hasSuffix(".tar.xz") ? PHPRelease.sourceURLBlock(version: version) : "url \"\(item.urls.stable.url)\""
        var stanza = ""
        if let resource {
            let resourceURL = release && resource.name == "oniguruma" && resource.versions.stable == PHPRelease.onigVersion
                ? PHPRelease.onigURLBlock : "url \"\(resource.urls.stable.url)\""
            stanza = #"""
              resource "\#(resource.name)" do
                \#(resourceURL.replacingOccurrences(of: "\n", with: "\n    "))
                sha256 "\#(resource.urls.stable.checksum.lowercased())"
              end

            """#
        }
        let ruby = #"""
        class \#(formulaClass) < Formula
          homepage "\#(homepage)"
          \#(mainURL.replacingOccurrences(of: "\n", with: "\n  "))
          version "\#(version)"
          sha256 "\#(item.urls.stable.checksum.lowercased())"
          keg_only "for DB Brew Server's local services"

        \#(stanza)
          def install
            ssl = "\#(paths[0])"
            %w[\#(paths.joined(separator: " "))].each do |keg|
              ENV.prepend_path "PKG_CONFIG_PATH", "#{keg}/lib/pkgconfig"
              ENV.prepend_path "HOMEBREW_INCLUDE_PATHS", "#{keg}/include"
              ENV.prepend_path "HOMEBREW_LIBRARY_PATHS", "#{keg}/lib"
              ENV.append "CPPFLAGS", "-I#{keg}/include"
              ENV.append "LDFLAGS", "-L#{keg}/lib"
            end
            \#(build.replacingOccurrences(of: "\n", with: "\n    "))
          end
        end

        """#
        return LocalRecipe(package: package, name: "dbbrew-\(package)@\(version)", version: version, ruby: ruby)
    }

    static func buildPath(_ url: URL) throws -> String {
        guard url.isFileURL, url.path.wholeMatch(of: #/(?:/[A-Za-z0-9@_+.-]+)+/#) != nil,
              !url.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw Problem(tr("无法安全地使用本机编译依赖路径。", "Cannot safely use the local build dependency path."))
        }
        return url.path
    }
}

