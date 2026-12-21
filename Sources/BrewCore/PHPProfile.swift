import Foundation

/// App-managed configuration is shared by the CLI and FPM of exactly one keg.
public struct PHPProfile: Sendable {
    public let prefix: URL
    public let folder: URL
    public var ini: URL { folder.appendingPathComponent("php.ini") }
    public var log: URL { folder.appendingPathComponent("extensions.log") }
    public var extensions: URL { folder.appendingPathComponent("Extensions") }

    public init(root: URL, prefix: URL) {
        self.prefix = prefix
        let rack = prefix.deletingLastPathComponent().lastPathComponent
        folder = root.appendingPathComponent("PHP").appendingPathComponent(rack)
            .appendingPathComponent(prefix.lastPathComponent)
    }

    private func read() throws -> String {
        let info = try ini.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else {
            throw Problem(tr("php.ini 必须是普通文件。", "php.ini must be a regular file."))
        }
        return try String(contentsOf: ini, encoding: .utf8)
    }

    /// Seed once from the PHP build's own config, without inheriting the
    /// launching shell's PHPRC or concatenating conf.d a second time.
    public func load() async throws -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: ini.path) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let location = try await query("bin/php", ["-n", "-r", "echo PHP_CONFIG_FILE_PATH;"])
            let source = URL(fileURLWithPath: location).appendingPathComponent("php.ini")
            let template = """
            [PHP]
            ; memory_limit = 128M
            ; upload_max_filesize = 2M
            ; post_max_size = 8M
            ; max_execution_time = 30
            ; display_errors = On
            ; error_reporting = E_ALL
            ; date.timezone = Asia/Shanghai

            """
            let data = location.hasPrefix("/") && fm.fileExists(atPath: source.path)
                ? try Data(contentsOf: source) : Data(template.utf8)
            guard String(data: data, encoding: .utf8) != nil else {
                throw Problem(tr("请将原有 php.ini 转换为 UTF-8。", "Convert the existing php.ini to UTF-8 first."))
            }
            do { try data.write(to: ini, options: .withoutOverwriting) }
            catch CocoaError.fileWriteFileExists { /* Another window seeded it first. */ }
        }
        return try read()
    }

    public struct Inventory: Decodable, Sendable {
        public let version: String
        public let modules: [String: String]
        public let zend: [String]
        public let file: String
        public init(version: String, modules: [String: String], zend: [String], file: String) {
            self.version = version
            self.modules = modules
            self.zend = zend
            self.file = file
        }
    }

    public func inventory() async throws -> Inventory {
        _ = try await load()
        return try await inventory(at: ini)
    }

    // Startup errors do not necessarily set a nonzero PHP exit status.
    private func inventory(at file: URL) async throws -> Inventory {
        let script = """
        $modules = [];
        foreach (get_loaded_extensions() as $ext) { $modules[$ext] = (string)phpversion($ext); }
        echo json_encode(['version'=>PHP_VERSION, 'modules'=>$modules,
            'zend'=>get_loaded_extensions(true), 'file'=>php_ini_loaded_file()]);
        """
        let result = try await query("bin/php", arguments(file) + ["-r", script])
        guard let report = try? JSONDecoder().decode(Inventory.self, from: Data(result.utf8)),
              URL(fileURLWithPath: report.file).resolvingSymlinksInPath().path == file.resolvingSymlinksInPath().path else {
            throw invalid(result.components(separatedBy: "{\"version\":").first ?? result)
        }
        return report
    }

    private func invalid(_ detail: String) -> Problem {
        Problem(tr("PHP 无法加载所选配置。", "PHP could not load this configuration.") + "\n" +
                String(detail.trimmingCharacters(in: .whitespacesAndNewlines).prefix(800)))
    }

    private func arguments(_ file: URL) -> [String] {
        ["-c", file.path, "-d", "display_startup_errors=1", "-d", "display_errors=stderr", "-d", "log_errors=0"]
    }

    private func query(_ tool: String, _ args: [String]) async throws -> String {
        let fm = FileManager.default
        let executable = prefix.appendingPathComponent(tool).resolvingSymlinksInPath()
        guard executable.path.hasPrefix(prefix.resolvingSymlinksInPath().path + "/"),
              fm.isExecutableFile(atPath: executable.path) else {
            throw Problem(tr("选中的 PHP 缺少 \(tool)。", "This PHP installation is missing \(tool)."))
        }
        let file = folder.appendingPathComponent(".result-\(UUID())")
        try Data().write(to: file, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: file) }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = args
        process.currentDirectoryURL = folder
        process.environment = Command.phpEnvironment(ProcessInfo.processInfo.environment)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while process.isRunning {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw Problem(tr("PHP 配置检测超时。", "PHP configuration check timed out."))
            }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let result = try String(contentsOf: file, encoding: .utf8)
        guard process.terminationStatus == 0 else { throw invalid(result) }
        return result
    }

    /// Check a sibling file with both SAPIs before modifying the active one.
    public func validate(_ content: String) async throws -> Inventory {
        guard !content.utf8.contains(0) else { throw invalid("NUL") }
        let candidate = folder.appendingPathComponent(".candidate-\(UUID()).ini")
        try Data(content.utf8).write(to: candidate, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: candidate) }
        let report = try await inventory(at: candidate)
        let fpm = try await query("sbin/php-fpm", arguments(candidate) + ["-m"])
        guard fpm.hasPrefix("[PHP Modules]"), !fpm.contains("PHP Startup:"), !fpm.contains("PHP Warning:") else {
            throw invalid(fpm)
        }
        return report
    }

    public func replace(_ text: String, expecting original: String) throws {
        guard try read().utf8.elementsEqual(original.utf8) else {
            throw Problem(tr("php.ini 已被修改，请重新打开后再保存。", "php.ini changed. Reopen it before saving."))
        }
        try Data(text.utf8).write(to: ini, options: .atomic)
    }
}
