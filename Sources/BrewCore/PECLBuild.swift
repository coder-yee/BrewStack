import CryptoKit
import Darwin
import Foundation

public struct PECLModule: Sendable {
    public let file: URL
    public let name: String
    public let isZend: Bool
    public let headers: URL?
}

/// Build against the selected keg, never Homebrew's currently linked PHP.
/// The caller tests the results and installs them in its own configuration tree.
public enum PECLBuild {
    static var invalidArchive: Problem {
        Problem(tr("PECL 源码包无效，或与所选扩展版本不符。", "Invalid PECL source archive or mismatched package version."))
    }

    static func safePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") &&
        path.rangeOfCharacter(from: .controlCharacters) == nil &&
        path.split(separator: "/").allSatisfy { $0 != ".." && $0 != "." }
    }

    static func validName(_ name: String) -> Bool {
        name.range(of: #"\A[A-Za-z0-9_][A-Za-z0-9._+-]{0,127}\z"#, options: .regularExpression) != nil && !name.contains("..")
    }

    // These official packages list one identical file twice, both in
    // package.xml and on disk. Pin the entire archive, not just the path.
    private static let repeatedMembers: [String: (size: Int, archiveSize: Int, sha256: String)] = [
        "openswoole-26.11.1/tests/openswoole_http_server/max_request_execution_time.phpt":
            (1723, 1474143, "0b3b05abfa1b57cc45fc303ec88c9eb33f5a4a90a7f7f125f960e009880d5f60"),
        "imagick-3.8.1/php_imagemagick_version_defs.h":
            (6319, 364008, "3a3587c0a524c17d0dad9673a160b90cd776e836838474e173b549ed864352ee"),
        "imagick-3.8.0/php_imagemagick_version_defs.h":
            (6319, 363874, "bda67461c854f20d6105782b769c524fc37388b75d4481d951644d2167ffeec6"),
        "imagick-3.7.0/php_imagemagick_version_defs.h":
            (6097, 360138, "5a364354109029d224bcbb2e82e15b248be9b641227f45e63425c06531792d3e"),
        "imagick-3.6.0/php_imagemagick_version_defs.h":
            (4644, 351361, "4e2965f2d70dd59a40e7957d56e590e731cad2669e9f89e0fca159d748d2947e"),
    ]

    // macOS bsdtar with numeric owners and C locale. Reject links, devices,
    // traversal, expansion bombs and duplicate files before writing members.
    static func checkListing(_ listing: String, archive: URL? = nil) throws {
        var size = 0, names = Set<String>()
        var repeated = false
        for row in listing.split(separator: "\n") {
            let fields = row.split(separator: " ", maxSplits: 8)
            guard fields.count == 9, let kind = fields[0].first, kind == "-" || kind == "d",
                  let bytes = Int(fields[4]), bytes >= 0, bytes <= 1_073_741_824 - size,
                  names.count < 100_000 else { throw invalidArchive }
            size += bytes
            let path = String(fields[8])
            if path == "./", kind == "d" { continue }
            let name = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
            guard safePath(name) else { throw invalidArchive }
            if !names.insert(name).inserted {
                guard !repeated, kind == "-", let allowed = repeatedMembers[name], bytes == allowed.size,
                      let archive, try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize == allowed.archiveSize,
                      SHA256.hash(data: try Data(contentsOf: archive)).map({ String(format: "%02x", $0) }).joined()
                        == allowed.sha256 else { throw invalidArchive }
                repeated = true
            }
        }
        guard !names.isEmpty else { throw invalidArchive }
    }

    struct Manifest {
        let module: String?
        let zend: Bool
        let defaults: [String]
        let files: XMLElement?

        init(xml: Data, package: String, version: String) throws {
            guard xml.count <= 32 * 1024 * 1024,
                  String(decoding: xml, as: UTF8.self).range(of: "<!ENTITY", options: .caseInsensitive) == nil,
                  let root = try XMLDocument(data: xml, options: .nodeLoadExternalEntitiesNever).rootElement(),
                  root.localName == "package" else { throw invalidArchive }
            func value(_ node: XMLElement?, _ key: String) -> String? {
                node?.elements(forName: key).first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let legacy = root.elements(forName: "release").first
            let release = value(root.elements(forName: "version").first, "release") ?? value(legacy, "version")
            guard value(root, "name")?.lowercased() == package.lowercased(), release == version,
                  value(root, "channel")?.lowercased() == "pecl.php.net" || value(root, "channel") == nil else {
                throw invalidArchive
            }
            let name = value(root, "providesextension")
            module = name.flatMap { validName($0) ? $0 : nil }
            let zendSource = root.elements(forName: "zendextsrcrelease").first
            zend = zendSource != nil
            let source = zendSource ?? root.elements(forName: "extsrcrelease").first ??
                legacy?.elements(forName: "configureoptions").first
            defaults = (source?.elements(forName: "configureoption") ?? []).compactMap { option in
                guard let key = option.attribute(forName: "name")?.stringValue,
                      let value = option.attribute(forName: "default")?.stringValue, !value.isEmpty else { return nil }
                return "--\(key)=\(value)"
            }
            files = root.elements(forName: "contents").first ?? legacy?.elements(forName: "filelist").first
        }

        // PEAR's md5sum is a per-file integrity check, not a signature.
        func verify(in source: URL) throws {
            func visit(_ parent: XMLElement, folder: URL, depth: Int) throws {
                guard depth < 64 else { throw invalidArchive }
                for case let item as XMLElement in parent.children ?? [] {
                    let name = item.attribute(forName: "name")?.stringValue ?? ""
                    if item.localName == "dir" {
                        if name == "/" || name == "." {
                            try visit(item, folder: folder, depth: depth + 1)
                        } else {
                            guard safePath(name) else { throw invalidArchive }
                            try visit(item, folder: folder.appendingPathComponent(name), depth: depth + 1)
                        }
                    } else if item.localName == "file", let expected = item.attribute(forName: "md5sum")?.stringValue {
                        guard safePath(name) else { throw invalidArchive }
                        let data = try Data(contentsOf: folder.appendingPathComponent(name), options: .mappedIfSafe)
                        let digest = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
                        guard digest == expected.lowercased() else {
                            throw Problem(tr("PECL 文件校验失败：\(name)", "PECL file checksum mismatch for \(name)."))
                        }
                    }
                }
            }
            if let files { try visit(files, folder: source, depth: 0) }
        }
    }

    static func arguments(defaults: [String], options: [String], phpConfig: URL) throws -> [String] {
        var result = ["--with-php-config=" + phpConfig.path]
        var keys = Set<String>()
        // An explicit --disable-X must also override the package's --enable-X.
        for arg in (defaults + options).reversed() {
            guard arg.utf8.count <= 2048,
                  let match = arg.wholeMatch(of: #/--(enable|disable|with|without)-([A-Za-z0-9_][A-Za-z0-9_.+-]*)(?:=[A-Za-z0-9_@./+,:=-]+)?/#),
                  match.2 != "php-config", match.2 != "php_config" else {
                throw Problem(tr("编译选项无效，请使用 --enable-名称 或 --with-名称=路径。",
                                 "Invalid configure option. Use --enable-name or --with-name=path."))
            }
            let key = (match.1.hasPrefix("with") ? "with-" : "enable-") + match.2
            if keys.insert(key).inserted { result.insert(arg, at: 1) }
        }
        return result
    }

    // Foundation shortens /private/var to /var. The kernel sandbox matches
    // the actual vnode path, so its parameter must come from realpath(3).
    static func sandboxPath(_ directory: URL) throws -> String {
        guard let full = realpath(directory.path, nil) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { free(full) }
        return String(cString: full)
    }

    public static func build(archive: URL, package: String, version: String, prefix: URL, brew: Brew,
                             directory: URL, options: [String], log: URL,
                             dependencyPrefixes: [URL] = [], extensionIncludes: [URL] = [],
                             loadedModules: Set<String> = []) async throws -> [PECLModule] {
        try await build(input: .pecl(archive), package: package, version: version, prefix: prefix, brew: brew,
                        directory: directory, options: options, log: log, dependencyPrefixes: dependencyPrefixes,
                        extensionIncludes: extensionIncludes, loadedModules: loadedModules)
    }

    enum Input {
        case pecl(URL)
        case bundled(PHPBundledSource)
    }

    static func build(input: Input, package: String, version: String, prefix: URL, brew: Brew, directory: URL,
                      options: [String], log: URL, dependencyPrefixes: [URL], extensionIncludes: [URL],
                      loadedModules: Set<String>) async throws -> [PECLModule] {
        let fm = FileManager.default
        guard validName(package), validName(version) else { throw invalidArchive }
        let phpize = prefix.appendingPathComponent("bin/phpize")
        let phpConfig = prefix.appendingPathComponent("bin/php-config")
        for tool in [phpize, phpConfig] where !fm.isExecutableFile(atPath: tool.path) {
            throw Problem(tr("所选 PHP 缺少编译工具 \(tool.lastPathComponent)。",
                             "The selected PHP installation has no \(tool.lastPathComponent)."))
        }
        let root = directory.resolvingSymlinksInPath().appendingPathComponent("build-" + UUID().uuidString)
        guard [root, prefix].allSatisfy({ $0.path.rangeOfCharacter(from: .whitespacesAndNewlines) == nil }) else {
            throw Problem(tr("phpize 要求临时构建目录和 PHP 安装路径不含空格。",
                             "phpize requires a build directory and PHP prefix without spaces."))
        }
        let unpack = root.appendingPathComponent("source")
        let tmp = root.appendingPathComponent("tmp")
        let home = root.appendingPathComponent("home")
        for folder in [root, unpack, tmp, home] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let sandboxRoot = try sandboxPath(root)
        let (baseEnvironment, make) = try toolEnvironment(root: root, prefix: prefix, brew: brew, dependencies: dependencyPrefixes)
        var environment = baseEnvironment
        func run(_ executable: URL, _ args: [String], in cwd: URL, output: URL? = nil) async throws {
            try Task.checkCancellation()
            let action = executable.lastPathComponent + " " + args.joined(separator: " ")
            let handle = try Log.open(log, action: action)
            let offset = try handle.offset()
            defer { try? handle.close() }
            let p = Process()
            // PECL builds run third-party scripts. Keep source extraction, compiler
            // caches, writes and temporary files inside this private build tree.
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            p.arguments = ["-D", "BUILD_ROOT=\(sandboxRoot)", "-p", profile, executable.path] + args
            p.environment = environment
            p.currentDirectoryURL = cwd
            p.standardInput = FileHandle.nullDevice
            p.standardError = handle
            var listing: FileHandle?
            if let output {
                try Data().write(to: output, options: .withoutOverwriting)
                listing = try FileHandle(forWritingTo: output)
            }
            defer { try? listing?.close() }
            p.standardOutput = listing ?? handle
            try p.run()
            defer { if p.isRunning { p.terminate() } }
            while p.isRunning {
                try await Task.sleep(nanoseconds: 100_000_000)
                if let listing, try listing.offset() > 32 * 1024 * 1024 { throw invalidArchive }
            }
            guard p.terminationStatus == 0 else {
                let tail = Log.tail(log, bytes: 2400, after: offset).split(whereSeparator: \.isNewline)
                let errors = tail.filter { $0.lowercased().contains("error") || $0.contains("not found") || $0.contains("Failed") || $0.contains("not permitted") }
                let detail = (errors.isEmpty ? tail : errors).suffix(4).joined(separator: "\n").suffix(600)
                let step = executable.lastPathComponent
                throw Problem(tr("\(package) 编译失败（\(step)），请检查依赖和编译日志。",
                                 "\(package) build failed at \(step). Check the dependencies and build log.") + "\n" + detail)
            }
        }

        let tar = URL(fileURLWithPath: "/usr/bin/tar")
        let listing = root.appendingPathComponent("files.txt")
        let archive: URL, members: [String]
        switch input {
        case .pecl(let file):
            archive = file
            members = []
        case .bundled(let php):
            guard version == php.version, PHPBundledSource.names.contains(package) else { throw invalidArchive }
            archive = root.appendingPathComponent("php.tar")
            try php.data.write(to: archive, options: .withoutOverwriting)
            members = ["php-\(version)/ext/\(package)"]
            if package == "soap", let sdk = environment["SDKROOT"] {
                environment["LIBXML_CFLAGS"] = "-I\(sdk)/usr/include/libxml2"
                environment["LIBXML_LIBS"] = "-lxml2"
            }
        }
        // bsdtar detects gzip and xz from the stream. Only extract the selected
        // extension from a verified PHP distribution, never its other sources.
        // PHP's test fixtures include non-ASCII paths escaped by bsdtar in
        // the C locale. Omit tests from both passes, retaining strict checks.
        let exclusions = members.isEmpty ? [] : ["--exclude", "*/tests"]
        try await run(tar, exclusions + ["--numeric-owner", "-tvf", archive.path] + members, in: root, output: listing)
        try checkListing(String(contentsOf: listing, encoding: .utf8), archive: archive)
        try await run(tar, exclusions + ["--no-xattrs", "--no-acls", "--no-fflags", "--no-mac-metadata",
                            "--no-same-owner", "--no-same-permissions", "-xf", archive.path] + members, in: unpack)
        let config: URL, manifest: Manifest?
        if let member = members.first {
            config = unpack.appendingPathComponent(member)
            manifest = nil
        } else {
            let entries = try fm.contentsOfDirectory(at: unpack, includingPropertiesForKeys: nil)
            guard let xml = ["package2.xml", "package.xml"].map({ unpack.appendingPathComponent($0) })
                .first(where: { fm.fileExists(atPath: $0.path) }),
                  let source = entries.first(where: { $0.lastPathComponent.lowercased() == "\(package)-\(version)".lowercased() })
            else { throw invalidArchive }
            let verified = try Manifest(xml: Data(contentsOf: xml, options: .mappedIfSafe), package: package, version: version)
            try verified.verify(in: source)
            config = try configDirectory(in: source)
            manifest = verified
        }
        let args = try arguments(defaults: manifest?.defaults ?? [], options: options, phpConfig: phpConfig)
        let modules = config.appendingPathComponent("modules")
        if fm.fileExists(atPath: modules.path),
           try fm.contentsOfDirectory(atPath: modules.path).contains(where: { $0.hasSuffix(".so") }) {
            throw invalidArchive
        }
        let include = try extensionIncludes.isEmpty ? nil : stageIncludes(extensionIncludes, at: config)
        if let include {
            environment["CPPFLAGS"] = ("-I" + include.path + " " + (environment["CPPFLAGS"] ?? ""))
                .trimmingCharacters(in: .whitespaces)
        }
        try prepareBuild(package: package.lowercased(), version: version, prefix: prefix, config: config,
                         include: include, loadedModules: loadedModules, arguments: args,
                         dependencies: dependencyPrefixes, environment: &environment)
        try await run(phpize, [], in: config)
        try await run(config.appendingPathComponent("configure"), args, in: config)
        try await run(make, ["-j\(min(4, ProcessInfo.processInfo.activeProcessorCount))"], in: config)
        // PHP generates this target for extensions which export C headers.
        // Redirect both destinations to the private staging tree. Never call
        // make install or write into a shared PHP keg.
        var headers: URL?
        let makefile = try String(contentsOf: config.appendingPathComponent("Makefile"), encoding: .utf8)
        if makefile.range(of: #"(?m)^INSTALL_HEADERS[ \t]*=[ \t]*[^ \r\n\t]"#, options: .regularExpression) != nil {
            let target = root.appendingPathComponent("headers")
            try fm.createDirectory(at: target, withIntermediateDirectories: false)
            try await run(make, ["install-headers", "INSTALL_ROOT=" + root.path, "phpincludedir=/headers"], in: config)
            guard try sandboxPath(target) == sandboxRoot + "/headers" else { throw invalidArchive }
            if try checkHeaders(in: target) { headers = target }
        }
        let products = try fm.contentsOfDirectory(at: modules, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "so" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !products.isEmpty else {
            throw Problem(tr("未生成 PHP 扩展文件，请检查编译选项。", "No PHP module was built. Check the configure options."))
        }
        return try products.map { file in
            let stem = file.deletingPathExtension().lastPathComponent
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .linkCountKey, .fileSizeKey])
            guard validName(stem), info.isRegularFile == true, info.isSymbolicLink != true, info.linkCount == 1,
                  (info.fileSize ?? 0) > 0, try sandboxPath(file).hasPrefix(sandboxRoot + "/") else { throw invalidArchive }
            let name = products.count == 1 ? manifest?.module ?? stem : stem
            return PECLModule(file: file, name: name, isZend: manifest?.zend ?? false, headers: headers)
        }
    }

    // Apply compatibility fixes only to the verified private build tree.
    // Never alter the downloaded archive, installed PHP or Homebrew links.
    static func prepareBuild(package: String, version: String, prefix: URL, config: URL, include: URL?,
                             loadedModules: Set<String>, arguments: [String], dependencies: [URL],
                             environment: inout [String: String]) throws {
        let fm = FileManager.default
        func replaceProbe(_ old: String, with new: String) throws {
            let file = config.appendingPathComponent("config.m4")
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains(old) {
                try text.replacingOccurrences(of: old, with: new).write(to: file, atomically: true, encoding: .utf8)
            }
        }
        switch package {
        case "memcache" where version == "8.2":
            // PHP 8.5 removed the old headers that forwarded to Zend.
            let php = prefix.appendingPathComponent("include/php")
            let compat = config.appendingPathComponent("dbbrew-compat")
            for name in ["smart_string", "smart_string_public"] {
                let old = "ext/standard/php_\(name).h", current = "Zend/zend_\(name).h"
                guard !fm.fileExists(atPath: php.appendingPathComponent(old).path),
                      fm.isReadableFile(atPath: php.appendingPathComponent(current).path) else { continue }
                let file = compat.appendingPathComponent(old)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#include <\(current)>\n".utf8).write(to: file, options: .withoutOverwriting)
            }
            if fm.fileExists(atPath: compat.path) {
                environment["CPPFLAGS"] = "-I" + compat.path + " " + (environment["CPPFLAGS"] ?? "")
            }
        case "pecl_http":
            // configure runs php -m with an empty PHPRC. Use the inventory
            // validated by the caller and the matching staged headers.
            guard loadedModules.contains("raphf"), let dir = include?.appendingPathComponent("ext/raphf"),
                  fm.isReadableFile(atPath: dir.appendingPathComponent("php_raphf.h").path) else { return }
            environment["PECL_cv_HAVE_EXT_raphf"] = "yes"
            environment["PECL_cv_EXT_raphf_INCDIR"] = dir.path
        case "xmldiff" where version == "1.1.6":
            environment["CXXFLAGS"] = "-std=c++11"
            try replaceProbe("PHP_ADD_LIBRARY(stdc++,,XMLDIFF_SHARED_LIBADD)",
                             with: "PHP_ADD_LIBRARY(c++,,XMLDIFF_SHARED_LIBADD)")
        case "oauth" where version == "2.0.10":
            // The upstream check only searches /usr/local and /usr, ignoring
            // both SDKROOT and the unlinked keg on Apple Silicon.
            guard arguments.contains("--with-curl") || arguments.contains("--with-curl=yes") else { return }
            let curl = dependencies.first { fm.isReadableFile(atPath: $0.appendingPathComponent("include/curl/easy.h").path) }
            environment["DBBREW_CURL_PREFIX"] = curl?.path ?? environment["SDKROOT"].map { $0 + "/usr" }
            try replaceProbe("for i in /usr/local /usr; do",
                             with: "for i in \"$DBBREW_CURL_PREFIX\" /usr/local /usr; do")
        default: break
        }
    }

    static func checkHeaders(in folder: URL) throws -> Bool {
        let fm = FileManager.default
        var hasFiles = false
        // Only copy ordinary files and directories. A symlink in the export
        // tree must not be able to point at unrelated local data.
        guard (try folder.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == false,
              let files = fm.enumerator(at: folder, includingPropertiesForKeys: nil) else { throw invalidArchive }
        for case let file as URL in files {
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .linkCountKey, .isDirectoryKey])
            guard info.isSymbolicLink == false else { throw invalidArchive }
            if info.isDirectory == true { continue }
            guard info.isRegularFile == true, info.linkCount == 1 else { throw invalidArchive }
            hasFiles = true
        }
        return hasFiles
    }

    static func stageIncludes(_ includes: [URL], at config: URL) throws -> URL {
        // phpize disallows whitespace. Use short private paths even when the
        // installed extension lives in ~/Library/Application Support.
        let fm = FileManager.default
        let overlay = config.appendingPathComponent("include/php")
        let extensions = overlay.appendingPathComponent("ext")
        try fm.createDirectory(at: extensions, withIntermediateDirectories: true)
        for folder in includes {
            guard try checkHeaders(in: folder) else { continue }
            let ext = folder.appendingPathComponent("ext")
            guard fm.fileExists(atPath: ext.path) else { continue }
            for item in try fm.contentsOfDirectory(at: ext, includingPropertiesForKeys: nil) {
                let destination = extensions.appendingPathComponent(item.lastPathComponent)
                if !fm.fileExists(atPath: destination.path) { try fm.copyItem(at: item, to: destination) }
            }
        }
        return overlay
    }

    private static func configDirectory(in source: URL) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: source.appendingPathComponent("config.m4").path) { return source }
        // Some packages keep their extension sources in a nested directory.
        guard let files = fm.enumerator(at: source, includingPropertiesForKeys: nil) else { throw invalidArchive }
        var candidates = [URL]()
        for case let url as URL in files where url.lastPathComponent == "config.m4" {
            candidates.append(url.deletingLastPathComponent())
        }
        guard candidates.count == 1 else {
            throw Problem(tr("源码包缺少唯一的 config.m4，无法使用 phpize 编译。",
                             "Cannot identify a single config.m4 in this PHP source package."))
        }
        return candidates[0]
    }

    private static let profile = """
        (version 1)
        (allow default)
        (deny network*)
        (deny file-write*)
        (allow file-write* (subpath (param "BUILD_ROOT")) (literal "/dev/null") (literal "/dev/tty"))
        """

    // Resolve only the kegs selected by preflight. No environment, global
    // search path or Homebrew links are changed by this operation.
    static func dependencyEnvironment(_ dependencies: [URL], brew: Brew) throws -> [String: String] {
        let cellar = brew.prefix.appendingPathComponent("Cellar").resolvingSymlinksInPath()
        var roots = [URL]()
        for input in dependencies {
            let root = input.resolvingSymlinksInPath()
            guard root.deletingLastPathComponent().deletingLastPathComponent().path == cellar.path,
                  root.path.wholeMatch(of: #/[A-Za-z0-9_@./+-]+/#) != nil else {
                throw Problem(tr("编译依赖路径无效。", "Invalid build dependency path."))
            }
            if !roots.contains(root) { roots.append(root) }
        }
        func folders(_ components: [String]) -> [String] {
            roots.flatMap { root in
                components.compactMap { component -> String? in
                    let url = root.appendingPathComponent(component)
                    var dir: ObjCBool = false
                    guard url.resolvingSymlinksInPath().path.hasPrefix(root.path + "/"),
                          FileManager.default.fileExists(atPath: url.path, isDirectory: &dir), dir.boolValue else { return nil }
                    return url.path
                }
            }
        }
        return [
            "PATH": folders(["bin"]).joined(separator: ":"),
            "CPPFLAGS": folders(["include"]).map { "-I" + $0 }.joined(separator: " "),
            "LDFLAGS": folders(["lib"]).map { "-L" + $0 }.joined(separator: " "),
            "PKG_CONFIG_PATH": folders(["lib/pkgconfig", "share/pkgconfig"]).joined(separator: ":"),
            "CMAKE_PREFIX_PATH": roots.map(\.path).joined(separator: ":")
        ].filter { !$0.value.isEmpty }
    }

    private static func toolEnvironment(root: URL, prefix: URL, brew: Brew, dependencies: [URL]) throws -> ([String: String], URL) {
        let bin = brew.prefix.appendingPathComponent("bin")
        let tools = brew.prefix.appendingPathComponent("opt/autoconf/bin")
        var environment = try dependencyEnvironment(dependencies, brew: brew)
        let extraBins = environment["PATH"]?.components(separatedBy: ":") ?? []
        let paths = [prefix.appendingPathComponent("bin").path] + extraBins + [tools.path, bin.path, "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        guard ["autoconf", "autoheader"].allSatisfy({ tool in
            paths.contains { FileManager.default.isExecutableFile(atPath: $0 + "/" + tool) }
        }) else {
            throw Problem(tr("编译 PHP 扩展需要 autoconf。请运行 brew install autoconf 后重试。",
                             "Building PHP extensions requires autoconf. Run brew install autoconf and try again."))
        }
        let home = root.appendingPathComponent("home").path
        let tmp = root.appendingPathComponent("tmp").path
        environment["HOME"] = home
        environment["TMPDIR"] = tmp + "/"
        environment["LC_ALL"] = "C"
        environment["PHPRC"] = home
        environment["PHP_INI_SCAN_DIR"] = home
        environment["CLANG_MODULE_CACHE_PATH"] = tmp + "/clang"
        let pkgFallbacks = ["/lib/pkgconfig", "/share/pkgconfig", "/opt/openssl@3/lib/pkgconfig"].map { brew.prefix.path + $0 }
        let explicit = environment["PKG_CONFIG_PATH"]?.components(separatedBy: ":") ?? []
        environment["PKG_CONFIG_PATH"] = (explicit + pkgFallbacks).joined(separator: ":")
        let toolsForBuild = try toolchain()
        environment["PATH"] = toolsForBuild.clang.deletingLastPathComponent().path + ":" + paths.joined(separator: ":")
        // Autoconf otherwise selects /usr/bin/g++, whose xcrun shim attempts
        // to cache files outside the sandbox for every C++ translation unit.
        let clangXX = toolsForBuild.clang.deletingLastPathComponent().appendingPathComponent("clang++")
        if FileManager.default.isExecutableFile(atPath: clangXX.path) { environment["CXX"] = "clang++" }
        environment["SDKROOT"] = toolsForBuild.sdk
        return (environment, toolsForBuild.make)
    }

    static func toolchain() throws -> (clang: URL, sdk: String, make: URL) {
        // Use actual Xcode tools instead of the /usr/bin shims, which try to
        // write a cache outside TMPDIR on every invocation in a sandbox.
        func xcrun(_ arguments: [String]) throws -> String {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = arguments
            process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            let path = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            process.waitUntilExit()
            guard process.terminationStatus == 0, path.hasPrefix("/") else {
                throw Problem(tr("找不到 macOS 编译工具。请先安装 Xcode 命令行工具。",
                                 "Install the Xcode Command Line Tools to build PHP extensions."))
            }
            return path
        }
        return (URL(fileURLWithPath: try xcrun(["--find", "clang"])), try xcrun(["--show-sdk-path"]),
                URL(fileURLWithPath: try xcrun(["--find", "make"])))
    }
}
