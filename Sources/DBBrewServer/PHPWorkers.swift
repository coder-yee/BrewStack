import Foundation
import BrewCore

/// A worker belongs to the running HTTP services that use its Homebrew keg.
/// Formula aliases for the same installation must share the same worker.
@MainActor
final class PHPWorkers {
    struct Worker {
        let process: Instance
        var owners: Set<UUID>
    }

    private var workers: [URL: Worker] = [:]
    private let runner: Runner
    private let root: URL

    init(runner: Runner, root: URL) {
        self.runner = runner
        self.root = root
    }

    func isUsing(_ prefix: URL) -> Bool { workers[prefix] != nil }

    func failedOwners(running: Set<UUID>) -> Set<UUID> {
        Set(workers.values.filter { !running.contains($0.process.id) }.flatMap(\.owners))
    }

    func needsCleanup(running: Set<UUID>) -> Bool {
        workers.values.contains { $0.owners.isEmpty || !$0.owners.isSubset(of: running) }
    }

    private func freePort(excluding reserved: Set<Int>) throws -> Int {
        for _ in 0..<128 {
            let port = Int.random(in: 20000...48000)
            if !reserved.contains(port), (try? Loopback.check([port])) != nil { return port }
        }
        throw Problem(tr("无法为 PHP 分配本机端口。", "No local port is available for PHP."))
    }

    func acquire(for web: Instance, in workspace: Workspace, brew: Brew, log: (URL) -> Void) async throws -> [String: Int] {
        var ports: [String: Int] = [:]
        let services = workspace.services
        let reserved = Set(services.flatMap(\.ports) + services.flatMap(\.sites).compactMap(\.proxyPort))
        for site in web.sites where site.isEnabled && site.proxyPort == nil && !site.php.isEmpty && ports[site.php] == nil {
            guard let name = workspace.phpFormula(site.php), let prefix = brew.installed(name) else {
                throw Problem(tr("请先为 \(site.host) 安装所选的 PHP 版本。", "Install the selected PHP version for \(site.host) first."))
            }
            if let existing = workers[prefix] {
                guard runner.active.contains(existing.process.id) else {
                    throw Problem(tr("PHP 已退出，请重新启动 HTTP 服务。", "PHP exited. Restart the HTTP service."))
                }
                workers[prefix]?.owners.insert(web.id)
                ports[site.php] = existing.process.port
                continue
            }
            let port = try freePort(excluding: reserved)
            let version = prefix.lastPathComponent
            let rack = prefix.deletingLastPathComponent().lastPathComponent
            let directory = root.appendingPathComponent("Run/PHP/\(rack)/\(version)")
            let file = directory.appendingPathComponent("service.log")
            log(file)
            try await ServiceGuard.waitForPreviousRun(log: file)
            var process = Instance(engine: .php, name: "PHP \(version)", port: port)
            process.formula = name
            let profile = PHPProfile(root: root, prefix: prefix)
            _ = try await profile.load()
            let plan = try Web.fpm(prefix: prefix, runtime: directory, port: port, ini: profile.ini)
            workers[prefix] = Worker(process: process, owners: [web.id])
            try await runner.start(process, plan: plan, log: file, brew: brew)
            ports[site.php] = port
        }
        return ports
    }

    /// Keep the same public FastCGI port and owners. A stopped version stays
    /// stopped. A rejected configuration must not strand the existing sites.
    func apply(_ text: String, replacing old: String, profile: PHPProfile, brew: Brew) async throws {
        guard let worker = workers[profile.prefix], runner.active.contains(worker.process.id) else {
            try profile.replace(text, expecting: old)
            return
        }
        let service = worker.process
        let directory = root.appendingPathComponent("Run").appendingPathComponent("PHP")
            .appendingPathComponent(profile.prefix.deletingLastPathComponent().lastPathComponent)
            .appendingPathComponent(profile.prefix.lastPathComponent)
        let log = directory.appendingPathComponent("service.log")
        let plan = try Web.fpm(prefix: profile.prefix, runtime: directory, port: service.port, ini: profile.ini)
        try profile.replace(text, expecting: old)
        var starting = false
        do {
            try await runner.stop(service)
            starting = true
            try await runner.start(service, plan: plan, log: log, brew: brew)
        } catch {
            let failure = error
            // Also restore the worker on cancellation of the original task.
            try await Task { @MainActor [runner] in
                try profile.replace(old, expecting: text)
                if starting && runner.active.contains(service.id) { try await runner.stop(service) }
                if !runner.active.contains(service.id) {
                    try await runner.start(service, plan: plan, log: log, brew: brew)
                }
            }.value
            throw failure
        }
    }

    func ownedPorts(by owner: UUID) -> Set<Int> {
        Set(workers.values.filter { $0.owners.contains(owner) }.map { $0.process.port })
    }

    // acquire() keeps old backends alive until the master accepts a new set.
    // On failure, retain the previous set, including any shared PHP processes.
    func retain(_ ports: Set<Int>, for owner: UUID) async throws {
        for (prefix, worker) in workers where worker.owners.contains(owner) && !ports.contains(worker.process.port) {
            workers[prefix]?.owners.remove(owner)
        }
        try await releaseUnused()
    }

    /// Also used on failed launches and unexpected Nginx exits.
    func releaseUnused() async throws {
        let running = runner.active
        var failure: Error?
        for (prefix, worker) in workers {
            let owners = worker.owners.intersection(running)
            workers[prefix]?.owners = owners
            if owners.isEmpty {
                do {
                    try await runner.stop(worker.process)
                    workers[prefix] = nil
                } catch { failure = error }
            }
        }
        if let failure { throw failure }
    }
}
