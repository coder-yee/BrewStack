import Foundation
import Darwin

public enum Loopback {
    static func listenError(_ port: Int) -> Int32 {
        guard (1...65535).contains(port) else { return EINVAL }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return errno }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = loopback(port)
        let length = socklen_t(address.sin_len)
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                if Darwin.bind(fd, $0, length) != 0 || Darwin.listen(fd, 1) != 0 { return errno }
                return 0
            }
        }
    }

    static func problem(_ port: Int, code: Int32) -> Problem {
        let address = "127.0.0.1:\(port)"
        if code == EADDRINUSE {
            return Problem(tr("\(address) 已被占用，请停止占用进程或更换端口。",
                              "\(address) is in use. Stop the other listener or choose another port."))
        }
        if PortAccess.requiresAccess(code) {
            return Problem(tr("没有权限监听 \(address)，请检查端口权限或更换端口。",
                              "Permission denied on \(address). Check access or choose a different port."))
        }
        return Problem(tr("无法监听 \(address)。", "Cannot listen on \(address).") + " " + String(cString: strerror(code)))
    }

    public static func check(_ ports: [Int]) throws {
        for port in ports {
            let code = listenError(port)
            if code != 0 { throw problem(port, code: code) }
        }
    }

    private static func loopback(_ port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    public static func available(_ port: Int) -> Bool {
        guard (1...65535).contains(port) else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = loopback(port)
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
        let length = socklen_t(address.sin_len)
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                if Darwin.connect(fd, $0, length) == 0 { return true }
                guard errno == EINPROGRESS else { return false }
                var status = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                guard poll(&status, 1, 60) == 1 else { return false }
                var code: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                return getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size) == 0 && code == 0
            }
        }
    }
}

public enum Log {
    public static func tail(_ url: URL, bytes: UInt64 = 32000, after offset: UInt64 = 0) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        guard let count = try? handle.seekToEnd() else { return "" }
        try? handle.seek(toOffset: max(offset, count > bytes ? count - bytes : 0))
        return String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
    }

    static func open(_ url: URL, action: String) throws -> FileHandle {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 2_000_000 {
            try Data(tail(url, bytes: 200_000).utf8).write(to: url, options: .atomic)
        } else if !fm.fileExists(atPath: url.path) {
            try Data().write(to: url, options: .withoutOverwriting)
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n[\(Date().formatted())] \(action)\n".utf8))
        return handle
    }
}

/// Tracks only processes started by this app. Never issues a global stop by service name.
@MainActor
public final class Runner {
    private var processes: [UUID: Process] = [:]
    public init() {}

    public var active: Set<UUID> {
        processes = processes.filter { $0.value.isRunning }
        return Set(processes.keys)
    }

    private func spawn(_ command: Command, log: URL, brew: Brew, label: String,
                       inherited: [FileHandle] = [], service: Engine? = nil) throws -> (process: Process, outputStart: UInt64) {
        let process = Process()
        process.executableURL = command.executable
        process.arguments = command.arguments
        let forBrew = command.executable == brew.executable
        var env = brew.processEnvironment(forBrew: forBrew)
        if forBrew && ["install", "version-install"].contains(command.arguments.first ?? "") {
            env = try brew.protectedEnvironment(env)
        }
        env.removeValue(forKey: "NGINX")
        // Foundation closes unrelated descriptors. Pass only the two verified
        // listeners via descriptors 0 and 1, keeping stderr for Nginx logs.
        if !inherited.isEmpty { env["NGINX"] = inherited.count == 1 ? "0;" : "0;1;" }
        process.environment = command.serviceEnvironment(env)
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let handle = try Log.open(log, action: label)
        defer { try? handle.close() }
        let outputStart = try handle.offset()
        process.standardInput = inherited.first ?? FileHandle.nullDevice
        process.standardOutput = inherited.count == 2 ? inherited[1] : handle
        process.standardError = handle
        if let service { try ServiceGuard.supervise(process, engine: service, log: log) }
        try process.run()
        return (process, outputStart)
    }

    public func execute(_ command: Command, log: URL, brew: Brew, label: String? = nil,
                        progress: ((String) -> Void)? = nil) async throws {
        let args = command.arguments
        let history: String?
        if command.executable == brew.executable, args.count == 4, args[0] == "extract",
           args[3] == "dbbrew/versions", args[1].hasPrefix("--version=") {
            let requested = args[2] + "@" + args[1].dropFirst("--version=".count)
            guard let formula = Brew.Formula(requested), formula.exactVersion != nil, formula.tap == nil else {
                throw Problem(tr("无法验证历史版本。", "Invalid historical version."))
            }
            let dir = try await localTap("versions", log: log, brew: brew)
            let file = dir.appendingPathComponent(requested + ".rb")
            if FileManager.default.fileExists(atPath: file.path) {
                guard file.resolvingSymlinksInPath().path == file.path else {
                    throw Problem(tr("已有配方是符号链接，已停止。", "Existing formula is a symbolic link."))
                }
                return
            }
            history = requested
        } else if args.count == 2, args[0] == "version-install" {
            history = args[1]
        } else { history = nil }
        if let recipe = command.recipe {
            try await prepare(recipe, log: log, brew: brew)
        }
        let title = label ?? command.executable.lastPathComponent
        guard let failure = try await attempt(command, log: log, brew: brew, label: title) else { return }
        // Only a confirmed historical install may need a local history clone.
        // Ignore older failures, ordinary build errors and third-party taps.
        guard command.executable == brew.executable, let history,
              let family = Brew.family(history), family != "mongodb-community",
              VersionEntry(formula: history).isHistorical,
              failure.output.contains("This command requires the tap homebrew/core.") ||
                failure.output.contains("homebrew/core is a shallow clone") else {
            throw failure.problem
        }
        progress?(tr("正在下载 homebrew/core 历史记录…", "Downloading homebrew/core history…"))
        let tap = Command(brew.executable, ["tap", "--force", "homebrew/core"])
        if let failed = try await attempt(tap, log: log, brew: brew, label: "brew tap --force homebrew/core") {
            throw Problem(tr("下载 homebrew/core 失败，已停止安装 \(history)。", "Could not download homebrew/core. Installation of \(history) stopped.") + "\n" + failed.summary)
        }
        progress?(tr("正在重新安装 \(history)…", "Retrying installation of \(history)…"))
        if let failed = try await attempt(command, log: log, brew: brew, label: title) {
            throw failed.problem
        }
    }

    private struct Failure {
        let name: String
        let code: Int32
        let output: String

        // Compare numeric addresses so bracketed and compressed IPv6 agree, while a
        // similarly named destination or a different port cannot implicate the proxy.
        private static func address(_ text: String) -> Data? {
            let host = text.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            var ipv4 = in_addr(), ipv6 = in6_addr()
            if inet_pton(AF_INET, host, &ipv4) == 1 { return withUnsafeBytes(of: ipv4) { Data($0) } }
            if inet_pton(AF_INET6, host, &ipv6) == 1 { return withUnsafeBytes(of: ipv6) { Data($0) } }
            return nil
        }

        func proxyProblem(_ proxy: String) -> Problem? {
            guard let url = URLComponents(string: proxy), let host = url.host, let port = url.port,
                  let expected = Self.address(host),
                  let scheme = url.scheme?.lowercased(),
                  let kind = ["http": "HTTP", "https": "HTTPS", "socks5h": "SOCKS5", "socks5": "SOCKS5"][scheme],
                  let curl = output.split(whereSeparator: \.isNewline).last(where: {
                      $0.trimmingCharacters(in: .whitespaces).hasPrefix("curl:")
                  }),
                  let match = curl.wholeMatch(of: #/\s*curl: \(7\) Failed to connect to (\S+) port ([0-9]+)(?:[: ].*)?/#),
                  Int(match.2) == port, Self.address(String(match.1)) == expected else { return nil }
            let ip = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            let endpoint = ip.contains(":") ? "[\(ip)]:\(port)" : "\(ip):\(port)"
            var message = tr("无法连接到 \(kind) 代理 \(endpoint)。请启动代理服务，或在应用设置中检查代理地址和端口。",
                             "Could not connect to the \(kind) proxy at \(endpoint). Start the proxy or check its address and port in Settings.")
            if let resource = output.firstMatch(of: #/Failed to download resource "([a-zA-Z0-9_@.+-]{1,128})"/#) {
                message += "\n" + tr("未能下载 \(resource.1)。", "Could not download \(resource.1).")
            }
            return Problem(message)
        }

        var summary: String {
            let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            let compiler = lines.filter { $0.contains(": error: ") || $0.contains(": fatal error: ")
                || $0.hasPrefix("CMake Error") || $0.hasPrefix("ld: library not found") }
            let errors = compiler.isEmpty ? lines.filter { $0.hasPrefix("Error:") } : compiler
            var seen = Set<String>()
            let compact = (errors.isEmpty ? Array(lines.suffix(4)) : errors).filter { line in
                // Homebrew can repeat the same resource error without its formula prefix.
                let key = line.range(of: "Failed to download resource ").map { String(line[$0.lowerBound...]) } ?? line
                return seen.insert(key).inserted
            }
            let summary = compact.prefix(errors.isEmpty ? 4 : 2).joined(separator: "\n")
                .replacingOccurrences(of: #"(?i)\b[a-z][a-z0-9+.-]*://\S+"#, with: "[URL]", options: .regularExpression)
            return String(summary.prefix(460))
        }
        var problem: Problem {
            Problem(tr("\(name) 执行失败（\(code)）。请查看运行日志。", "\(name) failed with exit code \(code). Check the log for details.") + "\n" + summary)
        }
    }

    private func attempt(_ command: Command, log: URL, brew: Brew, label: String,
                         inherited: [FileHandle] = []) async throws -> Failure? {
        let (process, offset) = try spawn(command, log: log, brew: brew, label: label, inherited: inherited)
        while process.isRunning { try await Task.sleep(nanoseconds: 120_000_000) }
        guard process.terminationStatus != 0 else { return nil }
        let failure = Failure(name: command.executable.lastPathComponent, code: process.terminationStatus,
                              output: Log.tail(log, after: offset))
        if command.executable == brew.executable,
           let issue = BrewCompatibility.issue(in: failure.output) { throw issue }
        if command.executable == brew.executable, let proxy = brew.network.proxy,
           let problem = failure.proxyProblem(proxy) { throw problem }
        return failure
    }

    public func start(_ item: Instance, plan: LaunchPlan, log: URL, brew: Brew) async throws {
        guard !active.contains(item.id) else { return }
        try await ServiceGuard.waitForPreviousRun(log: log)
        let listeners = try await PortAccess.acquire(item)
        try await start(item, plan: plan, log: log, brew: brew, inherited: listeners)
    }

    func start(_ item: Instance, plan: LaunchPlan, log: URL, brew: Brew, inherited: [FileHandle]) async throws {
        let process: Process
        do {
            defer { for file in inherited { try? file.close() } }
            guard !active.contains(item.id) else { return }
            try PortAccess.validate(inherited, for: item)
            for command in plan.setup {
                if !inherited.isEmpty, command.executable == plan.run.executable, command.arguments.contains("-t") {
                    if let failed = try await attempt(command, log: log, brew: brew, label: "nginx -t", inherited: inherited) {
                        throw failed.problem
                    }
                } else {
                    try await execute(command, log: log, brew: brew)
                }
            }
            process = try spawn(plan.run, log: log, brew: brew, label: tr("启动 \(item.name)", "Start \(item.name)"),
                                inherited: inherited, service: item.engine).process
        }
        processes[item.id] = process
        for _ in 0..<300 {
            try await Task.sleep(nanoseconds: 100_000_000)
            guard process.isRunning else {
                throw Problem(tr("\(item.name) 启动失败。", "\(item.name) failed to start.") + "\n" + Log.tail(log, bytes: 420))
            }
            if item.listeningPorts.allSatisfy(Loopback.available) { return }
        }
        try await stop(item)
        throw Problem(tr("\(item.name) 等待端口超时，请检查运行日志。", "Timed out waiting for \(item.name) to open its ports. Check the log for details."))
    }

    /// A successful signal alone does not mean that Nginx accepted the config.
    /// Query the default vhost, never a user's site or its PHP/proxy backend.
    public func reloadNginx(_ web: Instance) async throws {
        guard web.engine == .nginx, let master = processes[web.id], master.isRunning,
              let url = URL(string: "http://127.0.0.1:\(web.port)/"),
              kill(master.processIdentifier, SIGHUP) == 0 else {
            throw Problem(tr("无法重载 Nginx，请检查服务状态。", "Cannot reload Nginx. Check the service status."))
        }
        let revision = Web.siteRevision(web.sites)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForResource = 1
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var probe = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1)
        probe.httpMethod = "HEAD"
        probe.setValue("close", forHTTPHeaderField: "Connection")
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        var confirmed = false
        while master.isRunning, ContinuousClock.now < deadline {
            // New workers can accept requests briefly alongside retiring ones.
            // Confirm on a second connection before releasing old PHP backends.
            try await Task.sleep(nanoseconds: confirmed ? 120_000_000 : 50_000_000)
            guard let (_, response) = try? await session.data(for: probe),
                  let http = response as? HTTPURLResponse, http.statusCode == 404,
                  http.value(forHTTPHeaderField: "X-DB-Brew-Sites") == revision else {
                confirmed = false
                continue
            }
            if confirmed { return }
            confirmed = true
        }
        throw Problem(tr("未能确认 Nginx 已加载站点配置，请查看运行日志。",
                         "Could not confirm the Nginx site configuration. Check the service log."))
    }

    public func stop(_ item: Instance) async throws {
        guard let process = processes[item.id], process.isRunning else { return }
        // PostgreSQL requests a fast, transactional shutdown with SIGINT.
        if item.engine == .postgresql { process.interrupt() }
        else if item.engine == .php { kill(process.processIdentifier, SIGQUIT) } // Let PHP-FPM drain active requests.
        else { process.terminate() }
        for _ in 0..<200 {
            if !process.isRunning { processes[item.id] = nil; return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw Problem(tr("\(item.name) 仍在退出，请稍后重试。未强制终止进程。", "\(item.name) is still shutting down. The app did not force it to quit. Try again later."))
    }
}
