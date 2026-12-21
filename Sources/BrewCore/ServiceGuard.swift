import Darwin
import Foundation

/// A per-service launcher handles abrupt manager death without discovering or
/// signalling processes by name, port number or a PID saved on disk.
public enum ServiceGuard {
    public static func verifyInstallation() throws {
        _ = try executable()
    }

    private static func executable() throws -> URL {
        let fm = FileManager.default
        let bundle = Bundle(for: Runner.self)
        var locations: [URL] = []
        if bundle.bundleURL.pathExtension == "app" {
            locations.append(bundle.bundleURL.appendingPathComponent("Contents/Helpers/DBBrewGuard"))
        } else {
            // SwiftPM executables and XCTest bundles share the products folder.
            if bundle.bundleURL.pathExtension == "xctest" {
                locations.append(bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("DBBrewGuard"))
            }
            if let binary = bundle.executableURL {
                locations.append(binary.deletingLastPathComponent().appendingPathComponent("DBBrewGuard"))
            }
        }
        guard let file = locations.first(where: { fm.isExecutableFile(atPath: $0.path) }) else {
            throw Problem(tr("未找到服务监护程序，请重新安装完整的应用。",
                             "Service launcher missing. Reinstall the complete application."))
        }
        return file
    }

    // Logs already have independent locations for each service and PHP keg.
    static func lockFile(for log: URL) -> URL { log.appendingPathExtension("guard") }

    static func supervise(_ process: Process, engine: Engine, log: URL) throws {
        guard let target = process.executableURL, target.isFileURL, target.path.hasPrefix("/") else {
            throw Problem(tr("服务路径无效。", "Invalid service path."))
        }
        let mode = engine == .php ? "php" : engine == .postgresql ? "postgres" : "term"
        let arguments = [String(getpid()), mode, lockFile(for: log).path, target.path] + (process.arguments ?? [])
        process.executableURL = try executable()
        process.arguments = arguments
    }

    /// An unlocked file after a crash or reboot is harmless. Never unlink it,
    /// since another launcher could be concurrently taking a lock on it.
    static func isDraining(log: URL) throws -> Bool {
        let fd = open(lockFile(for: log).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return false }
        let invalid = Problem(tr("无法验证服务锁，请检查运行目录。", "Cannot verify the service lock. Check the runtime folder."))
        guard fd >= 0 else { throw invalid }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0 else { throw invalid }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { return false }
        guard errno == EWOULDBLOCK else { throw invalid }
        return true
    }

    public static func waitForPreviousRun(log: URL) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while try isDraining(log: log) {
            guard ContinuousClock.now < deadline else {
                throw Problem(tr("上次的服务仍在运行或退出中，请稍后重试。", "The previous service is still running or shutting down. Retry shortly."))
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
