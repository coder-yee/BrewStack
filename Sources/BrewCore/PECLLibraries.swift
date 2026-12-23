import Foundation

/// Native dependencies are separate from PECL package dependencies. Only
/// names in this table may be proposed to Homebrew, never arbitrary text
/// received from a package, a configure script, or the user.
public struct PECLLibraries: Equatable, Sendable {
    public private(set) var missing: [String] = []
    public private(set) var prefixes: [URL] = []
    public private(set) var options: [String] = []
    public private(set) var reused: [String] = []

    // A bare --with-foo asks configure to auto-detect. Keep the actual
    // resolved prefix in that case, and respect explicit choices otherwise.
    public func buildOptions(_ flags: [String]) -> [String] {
        // Keep the original order so a later --with can undo --without.
        // PECLBuild.arguments removes earlier occurrences of the same option.
        options + flags.map { flag in
            let key = flag.hasSuffix("=yes") ? String(flag.dropLast(4)) : flag
            return options.first { $0.hasPrefix(key + "=") } ?? flag
        }
    }

    public init(package: String, version: String, options flags: [String], brew: Brew, phpPrefix: URL? = nil) throws {
        try self.init(package: package, version: version, options: flags, brew: brew, phpPrefix: phpPrefix,
                      sdk: try? PECLBuild.toolchain().sdk)
    }

    init(package: String, version: String, options flags: [String], brew: Brew, phpPrefix: URL? = nil,
         sdk: @autoclosure () -> String?) throws {
        // Validate before requesting any installation, including build tools.
        let phpConfig = URL(fileURLWithPath: "/php-config")
        _ = try PECLBuild.arguments(defaults: [], options: flags, phpConfig: phpConfig)
        var values: [String: String] = [:]
        for flag in flags {
            let parts = flag.dropFirst(2).split(separator: "=", maxSplits: 1)
            let name = String(parts[0])
            let value = parts.count == 2 ? String(parts[1]) : "yes"
            if name.hasPrefix("disable-") { values["enable-" + name.dropFirst(8)] = "no" }
            else if name.hasPrefix("without-") { values["with-" + name.dropFirst(8)] = "no" }
            else { values[name] = value }
        }
        func enabled(_ name: String, _ fallback: Bool = false) -> Bool {
            guard let value = values[name] else { return fallback }
            return !["no", "false", "0", "auto", "bundled"].contains(value.lowercased())
        }
        // Resolve once and only for a compatible missing library. Preview supplies
        // the SDK it already looked up, staging uses the active build toolchain.
        lazy var sdkPath = sdk()
        var invalidPrefix: String?
        func need(_ formula: String, _ header: String, _ libs: [String], _ option: String? = nil,
                  alternatives: [String] = [], otherHeaders: [String] = [], tools: [String] = [],
                  allowSDK: Bool = false) {
            // Explicit absolute prefixes are already part of the user's build
            // instructions. Never install a second copy behind their back.
            if let option, let custom = values[option], custom.hasPrefix("/") {
                guard Self.complete(URL(fileURLWithPath: custom), headers: [header] + otherHeaders, libraries: libs, tools: tools)
                else { invalidPrefix = custom; return }
                reused.append(formula + " " + custom)
                return
            }
            for rack in [formula] + alternatives {
                for inc in [header] + otherHeaders {
                    if let keg = Self.find(brew, rack, header: inc, libraries: libs, tools: tools) {
                        if !prefixes.contains(keg) {
                            prefixes.append(keg)
                            reused.append(rack + " " + keg.lastPathComponent)
                        }
                        if let option { self.options.append("--" + option + "=" + keg.path) }
                        return
                    }
                }
            }
            // clang already uses SDKROOT. Keep SDK paths out of the Cellar search
            // paths, but tell configure where to find headers it checks directly.
            if allowSDK, let sdk = sdkPath {
                let root = URL(fileURLWithPath: sdk).resolvingSymlinksInPath()
                let files = ["usr/" + header] + libs.map { "usr/lib/lib\($0).tbd" }
                let args = option.map { ["--" + $0 + "=" + sdk + "/usr"] } ?? []
                if files.allSatisfy({ Self.readable($0, under: root) }),
                   (try? PECLBuild.arguments(defaults: [], options: args, phpConfig: phpConfig)) != nil {
                    self.options += args
                    reused.append(formula + " (macOS SDK)")
                    return
                }
            }
            if !missing.contains(formula) { missing.append(formula) }
        }
        need("autoconf", "share/autoconf/autom4te.cfg", [], tools: ["bin/autoconf", "bin/autoheader", "bin/autom4te"])
        need("pkgconf", "bin/pkg-config", [], tools: ["bin/pkg-config"])

        func openssl(_ option: String? = nil, event: Bool = false) throws {
            // Check only SSL-enabled builds. PHP and libevent may come from
            // independent Homebrew installations using different OpenSSL ABIs.
            let phpMajor = phpPrefix.flatMap { Self.sslMajor(of: $0.appendingPathComponent("bin/php")) }
            let eventMajor = event ? prefixes.lazy.compactMap { prefix -> Int? in
                let file = prefix.appendingPathComponent("lib/libevent_openssl.dylib")
                return Self.sslMajor(of: file)
            }.first : nil
            let customMajor = option.flatMap { values[$0] }.flatMap { path -> Int? in
                guard path.hasPrefix("/") else { return nil }
                return Self.sslMajor(of: URL(fileURLWithPath: path).appendingPathComponent("lib/libssl.dylib"))
            }
            let majors = Set([phpMajor, eventMajor, customMajor].compactMap { $0 })
            guard majors.count <= 1, majors.isSubset(of: [3, 4]) else {
                let tip = event ? tr("可使用 --without-event-openssl 关闭此功能。", "Use --without-event-openssl to disable this feature.") : ""
                throw Problem(tr("所选 PHP 与扩展依赖的 OpenSSL 主版本不兼容。", "Incompatible OpenSSL versions for the selected PHP and extension dependencies.") + tip)
            }
            let formula = majors.first == 4 ? "openssl@4" : "openssl@3"
            need(formula, "include/openssl/ssl.h", ["ssl", "crypto"], option,
                 alternatives: majors.isEmpty ? ["openssl@4"] : [])
        }
        func zlib(_ option: String? = nil) {
            need("zlib", "include/zlib.h", ["z"], option, allowSDK: true)
        }
        func zstd(_ option: String? = nil) { need("zstd", "include/zstd.h", ["zstd"], option) }
        func lz4(_ option: String? = nil) { need("lz4", "include/lz4.h", ["lz4"], option) }
        func sasl() {
            need("cyrus-sasl", "include/sasl/sasl.h", ["sasl2"], allowSDK: true)
        }

        let key = package.lowercased()
        switch key {
        case "ftp" where enabled("with-ftp-ssl"): try openssl()
        case "imagick":
            need("imagemagick", "include/ImageMagick-7/MagickWand/MagickWand.h", ["MagickWand", "MagickCore"], "with-imagick",
                 alternatives: ["imagemagick-full", "imagemagick@6", Brew.magickRecipeName], otherHeaders: ["include/ImageMagick-6/wand/MagickWand.h"],
                 tools: ["bin/MagickWand-config"])
        case "gmagick":
            need("graphicsmagick", "include/GraphicsMagick/wand/magick_wand.h", ["GraphicsMagickWand", "GraphicsMagick"],
                 "with-gmagick", tools: ["bin/GraphicsMagickWand-config"])
        case "memcache":
            zlib("with-zlib-dir")
        case "memcached":
            need("libmemcached", "include/libmemcached/memcached.h", ["memcached"], "with-libmemcached-dir")
            zlib("with-zlib-dir")
            if enabled("enable-memcached-sasl", true) { sasl() }
            if enabled("with-zstd") { zstd() }
            if enabled("enable-memcached-protocol") {
                need("libevent", "include/event2/event.h", ["event"], alternatives: ["dbbrew-libevent@2.1.13"])
            }
        case "redis":
            if enabled("enable-redis-lzf"), enabled("with-liblzf") {
                need("liblzf", "include/lzf.h", ["lzf"], "with-liblzf")
            }
            if enabled("enable-redis-zstd"), enabled("with-libzstd", true) { zstd("with-libzstd") }
            if enabled("enable-redis-lz4"), enabled("with-liblz4", true) { lz4("with-liblz4") }
        case "swoole", "openswoole":
            // PECL sets --enable-brotli=yes even though Swoole 5/6 can build
            // without it. Use an existing keg, but install only on request.
            if key == "swoole" {
                let libs = ["brotlienc", "brotlidec"]
                let header = "include/brotli/encode.h"
                if enabled("enable-brotli") || enabled("with-brotli-dir") {
                    need("brotli", header, libs, "with-brotli-dir")
                } else if version.hasPrefix("5.") || version.hasPrefix("6."), values["enable-brotli"] == nil {
                    if values["with-brotli-dir"] == nil,
                       let keg = Self.find(brew, "brotli", header: header, libraries: libs, tools: []),
                       Self.readable("include/brotli/decode.h", under: keg) {
                        prefixes.append(keg)
                        reused.append("brotli " + keg.lastPathComponent)
                        self.options.append("--with-brotli-dir=" + keg.path)
                    } else {
                        self.options.append("--disable-brotli")
                    }
                }
            }
            if enabled("enable-openssl") || enabled("with-openssl-dir") { try openssl("with-openssl-dir") }
            if key == "swoole", enabled("enable-zstd") { zstd() }
            if enabled("enable-cares") { need("c-ares", "include/ares.h", ["cares"]) }
            if enabled(key == "openswoole" ? "with-postgres" : "enable-swoole-pgsql") {
                need("libpq", "include/libpq-fe.h", ["pq"], key == "openswoole" ? "with-postgres" : nil,
                     alternatives: ["libpq@17", "libpq@16"])
            }
            if enabled(key == "openswoole" ? "enable-hook-curl" : "enable-swoole-curl") {
                need("curl", "include/curl/curl.h", ["curl"], allowSDK: true)
            }
            if key == "swoole" {
                if enabled("enable-swoole-sqlite") { need("sqlite", "include/sqlite3.h", ["sqlite3"], allowSDK: true) }
                if enabled("with-swoole-odbc") { need("unixodbc", "include/sql.h", ["odbc"]) }
                if enabled("with-swoole-ssh2") { need("libssh2", "include/libssh2.h", ["ssh2"], "with-swoole-ssh2") }
            }
        case "mongodb":
            // The official releases bundle the C driver. Auto-detected codecs
            // are not permission to install extra packages.
            if enabled("with-mongodb-system-libs") {
                need("mongo-c-driver", "include/mongoc-2.0/mongoc/mongoc.h", ["mongoc", "bson"],
                     otherHeaders: ["include/mongoc2/mongoc/mongoc.h", "include/libmongoc-1.0/mongoc/mongoc.h"])
                // The following switches configure the bundled C driver only.
                break
            }
            if enabled("with-mongodb-snappy") { need("snappy", "include/snappy-c.h", ["snappy"]) }
            if values["with-mongodb-zlib"] == "system" { zlib() }
            if enabled("with-mongodb-zstd") { zstd() }
            if let saslMode = values["with-mongodb-sasl"], ["yes", "cyrus"].contains(saslMode) { sasl() }
            if values["with-mongodb-ssl"] == "openssl" { try openssl() }
            if values["with-mongodb-utf8proc"] == "system" { need("utf8proc", "include/utf8proc.h", ["utf8proc"]) }
        case "yaml": need("libyaml", "include/yaml.h", ["yaml"], "with-yaml", alternatives: [Brew.yamlRecipeName])
        case "ssh2": need("libssh2", "include/libssh2.h", ["ssh2"], "with-ssh2")
        case "rdkafka": need("librdkafka", "include/librdkafka/rdkafka.h", ["rdkafka"], "with-rdkafka")
        case "amqp":
            need("rabbitmq-c", "include/amqp.h", ["rabbitmq"], "with-librabbitmq-dir", otherHeaders: ["include/rabbitmq-c/amqp.h"])
        case "event":
            let ssl = enabled("with-event-openssl", true)
            var libs = ["event"]
            if enabled("with-event-extra", true) { libs.append("event_extra") }
            if enabled("with-event-pthreads") { libs.append("event_pthreads") }
            if ssl { libs.append("event_openssl") }
            need("libevent", "include/event2/event.h", libs, "with-event-libevent-dir", alternatives: ["dbbrew-libevent@2.1.13"])
            if ssl { try openssl("with-openssl-dir", event: true) }
        case "zmq":
            need("zeromq", "include/zmq.h", ["zmq"], "with-zmq")
            if enabled("with-czmq") { need("czmq", "include/czmq.h", ["czmq"], "with-czmq") }
        case "vips": need("vips", "include/vips/vips.h", ["vips"], "with-vips")
        case "zip": need("libzip", "include/zip.h", ["zip"])
        case "zstd": if enabled("with-libzstd") { zstd("with-libzstd") }
        case "lz4": if enabled("with-lz4-includedir") { lz4() }
        case "brotli":
            if enabled("with-libbrotli") { need("brotli", "include/brotli/encode.h", ["brotlienc", "brotlidec"]) }
        case "cassandra":
            need("cassandra-cpp-driver", "include/cassandra.h", ["cassandra"])
            need("libuv", "include/uv.h", ["uv"])
            need("gmp", "include/gmp.h", ["gmp"])
        case "maxminddb":
            if !enabled("with-maxminddb-bundled") { need("libmaxminddb", "include/maxminddb.h", ["maxminddb"]) }
        case "gearman": need("gearman", "include/libgearman-1.0/gearman.h", ["gearman"], "with-gearman")
        case "rrd": need("rrdtool", "include/rrd.h", ["rrd"], "with-rrd")
        case "sqlsrv", "pdo_sqlsrv": need("unixodbc", "include/sql.h", ["odbc"])
        case "uuid": need("util-linux", "include/uuid/uuid.h", ["uuid"], "with-uuid")
        case "libsodium", "sodium": need("libsodium", "include/sodium.h", ["sodium"], "with-sodium")
        default:
            if let sdk = try PECLExtraLibraries.verifySDK(package: key, flags: values, brew: brew) {
                self.options.append(sdk)
            }
            if key == "imap", enabled("with-imap-ssl", true) { try openssl() }
            for item in PECLExtraLibraries.requirements(package: key, version: version, flags: values) {
                need(item.name, item.header, item.libraries, item.option, alternatives: item.alternatives,
                     otherHeaders: item.otherHeaders, tools: item.tools, allowSDK: item.allowSDK)
            }
        }
        if let invalidPrefix {
            throw Problem(tr("指定目录缺少所需的头文件或库：\(invalidPrefix)",
                             "Required headers or libraries are missing from \(invalidPrefix)."))
        }
    }

    static func sslMajor(in linkage: String) -> Int? {
        guard let match = linkage.firstMatch(of: #//lib(?:ssl|crypto)\.(\d+)(?:\.\d+)*\.dylib/#) else { return nil }
        return Int(match.1)
    }

    private static func sslMajor(of file: URL) -> Int? {
        guard FileManager.default.isReadableFile(atPath: file.path) else { return nil }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/otool")
        process.arguments = ["-L", file.path]
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return sslMajor(in: String(decoding: output, as: UTF8.self))
    }

    static func find(_ brew: Brew, _ rack: String, header: String, libraries: [String], tools: [String]) -> URL? {
        let files = [header] + tools
        let unversioned = libraries.map { "lib/lib\($0).dylib" }
        let preferred = brew.library(rack, series: nil, files: files + unversioned, executable: tools.first)
        guard let keg = preferred ?? brew.library(rack, series: nil, files: files, executable: tools.first),
              complete(keg, headers: [header], libraries: libraries, tools: tools) else { return nil }
        return keg
    }

    private static func readable(_ name: String, under base: URL) -> Bool {
        let url = base.appendingPathComponent(name).resolvingSymlinksInPath()
        return url.path.hasPrefix(base.path + "/") && FileManager.default.isReadableFile(atPath: url.path) &&
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static func complete(_ keg: URL, headers: [String], libraries: [String], tools: [String]) -> Bool {
        let fm = FileManager.default
        let base = keg.resolvingSymlinksInPath()
        func valid(_ name: String) -> Bool { readable(name, under: base) }
        guard headers.contains(where: valid),
              tools.allSatisfy({ valid($0) && fm.isExecutableFile(atPath: base.appendingPathComponent($0).path) }) else { return false }
        if libraries.isEmpty { return true }
        let dir = base.appendingPathComponent("lib")
        guard dir.resolvingSymlinksInPath().path == dir.path,
              let list = try? fm.contentsOfDirectory(atPath: dir.path) else { return false }
        return libraries.allSatisfy { name in
            let prefix = "lib" + name
            return list.contains { file in
                guard file.hasPrefix(prefix), file.hasSuffix(".dylib") else { return false }
                let suffix = file.dropFirst(prefix.count)
                let mongo2 = (name == "mongoc" || name == "bson") && suffix.hasPrefix("2.")
                return (suffix.hasPrefix(".") || suffix.hasPrefix("-") || mongo2) && valid("lib/" + file)
            }
        }
    }
}
