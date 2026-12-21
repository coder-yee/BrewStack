import AppKit
import BrewCore

@MainActor
enum PHPTerminal {
    static func open(prefix: URL, ini: URL, brewPrefix: URL) async throws {
        let file = try launcher(prefix: prefix, ini: ini, brewPrefix: brewPrefix)
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        do {
            try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
                NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: .init()) { app, error in
                    if let error { reply.resume(throwing: error) }
                    else if app != nil { reply.resume() }
                    else { reply.resume(throwing: Problem(tr("无法打开终端。", "Could not open Terminal."))) }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    // Launch Services can return before Terminal reads the script. The script
    // removes its own file on entry and only exports variables to its child.
    static func launcher(prefix: URL, ini: URL, brewPrefix: URL) throws -> URL {
        let fm = FileManager.default
        let cli = prefix.appendingPathComponent("bin/php")
        func regularFile(_ url: URL) -> Bool {
            url.isFileURL && (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        guard regularFile(cli), fm.isExecutableFile(atPath: cli.path),
              regularFile(ini), fm.isReadableFile(atPath: ini.path),
              !prefix.path.contains(":"), !brewPrefix.path.contains(":") else {
            throw Problem(tr("请检查所选版本的 PHP 命令行程序和 php.ini 路径。",
                             "Check the selected PHP executable and php.ini paths."))
        }
        func quote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let path = [prefix.appendingPathComponent("bin"), prefix.appendingPathComponent("sbin"),
                    brewPrefix.appendingPathComponent("bin")].map(\.path).joined(separator: ":")
        let script = """
        #!/bin/zsh -f
        /bin/rm -f -- "$0"
        cd -- "$HOME" || exit 1
        export PATH=\(quote(path)):"$PATH"
        export PHPRC=\(quote(ini.path))
        unset PHP_INI_SCAN_DIR
        \(quote(cli.path)) -r 'echo "PHP ", PHP_VERSION, PHP_EOL, php_ini_loaded_file(), PHP_EOL;'
        exec /bin/zsh -f -i

        """
        let file = fm.temporaryDirectory.appendingPathComponent("DBBrew-PHP-\(UUID().uuidString).command")
        try Data(script.utf8).write(to: file, options: .withoutOverwriting)
        do {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            return file
        } catch {
            try? fm.removeItem(at: file)
            throw error
        }
    }
}
