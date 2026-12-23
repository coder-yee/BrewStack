import SwiftUI
import BrewCore

enum Request {
    case install(String), trust(service: UUID, site: UUID, host: String)
    var title: String {
        switch self {
        case .install(let request):
            let name = PHPSourceArchive(urlString: request).map { "PHP " + $0.version } ?? request
            return tr("通过 Homebrew 安装 \(name)？", "Install \(name) with Homebrew?")
        case .trust(_, _, let host): return tr("信任 \(host) 的站点证书？", "Trust the certificate for \(host)?")
        }
    }
    var detail: String {
        switch self {
        case .install(let name):
            let archive = PHPSourceArchive(urlString: name)
            if (archive?.formula ?? name) == "php@7.4.33" {
                return tr("PHP 7.4 已停止维护，仅建议本地使用。将校验 php.net 源码，应用 OpenSSL 3 兼容补丁并独立编译，保留现有版本和链接。",
                          "PHP 7.4 is end of life. Use it for local development only. Homebrew will verify the php.net source, apply an OpenSSL 3 compatibility patch and build separately, preserving existing versions and links.")
            }
            if archive != nil || (name.hasPrefix("php@8.") && VersionEntry(formula: name).isHistorical) {
                return tr("通过本机 Brew 编译指定版本，校验源码并保留已有版本和链接。无需下载 homebrew/core。",
                          "Build the exact PHP release via Homebrew. Verify the source and preserve existing versions and links. No homebrew/core clone needed.")
            }
            if name.contains("/") { return tr("将使用第三方 Tap。请确认来源可信。", "Only proceed if you trust this third-party tap.") }
            if name == "mongodb-community" {
                #if arch(x86_64)
                if #unavailable(macOS 15) {
                    return tr("使用 dbbrew/local 安装 MongoDB 官方服务端。为兼容旧系统，安装副本会链接本机 LLVM 并在本地签名。",
                              "Install the MongoDB server via dbbrew/local. For older macOS, the copy will use the installed LLVM runtime and a local signature.")
                }
                return tr("通过 dbbrew/local 安装 MongoDB 官方服务端。", "Install the official MongoDB server via dbbrew/local.")
                #endif
            }
            if name.contains("mongodb-community") { return tr("使用 MongoDB 官方 Tap（mongodb/brew）。", "Uses the official MongoDB tap (mongodb/brew).") }
            if VersionEntry(formula: name).isHistorical {
                return tr("优先匹配同版本的官方包。需要历史配方时，仅从 GitHub 获取该版本的配方，再由 Homebrew 下载源码和依赖进行编译。不会克隆 homebrew/core。",
                          "Homebrew will look for an exact match first. For older versions, only the requested formula is fetched from GitHub. Homebrew may download source and dependencies to build it. No homebrew/core clone is needed.")
            }
            return tr("复用现有版本，保留已有链接。若官方包要求升级依赖，可能通过 dbbrew/local 编译精简版。",
                      "Reuse compatible packages and keep existing links. If dependencies would be upgraded, a minimal build via dbbrew/local may be used.")
        case .trust: return tr("仅为当前用户信任这张 SSL 证书。证书更新后需重新确认。", "Trust only this SSL certificate for the current user. Renewed certificates require approval again.")
        }
    }
    var action: String {
        switch self {
        case .install: return tr("安装", "Install")
        case .trust: return tr("信任", "Trust")
        }
    }
}

@MainActor
final class Store: ObservableObject {
    static let shared = Store()
    @Published private(set) var preferences = AppPreferences()
    private var network: BrewNetwork?
    private let detectBrew: () -> Brew?
    @Published var workspace = Workspace()
    @Published var page: SectionID = .database
    @Published var brew: Brew?
    @Published var paths: [String: URL] = [:]
    @Published var active: Set<UUID> = []
    @Published var untrustedSites: Set<UUID> = []
    @Published var problem: String?
    @Published var busy: String?
    @Published private(set) var dependencyRevision = 0
    @Published private(set) var checkingDependencies = false
    @Published private(set) var dependencyReport: DependencyReport?
    @Published var portState: PortState = .checking
    @Published var showPortPrompt = false
    var pendingWeb: (item: Instance, restart: Bool, enableSite: UUID?)?
    var hostsWriter: ([Site]) async throws -> Void = Hosts.sync
    private(set) var hostsJob: Task<Void, Never>?
    private var hostsRevision = 0
    var portCheckID = 0
    private var requestedCheck = false
    var installLog: URL { root.appendingPathComponent("Homebrew.log") }
    var currentLog: URL { operationLog ?? installLog }
    private var operationLog: URL?
    let root: URL
    let runner = Runner()
    private(set) lazy var workers = PHPWorkers(runner: runner, root: root)
    private var configuredServices: Workspace { Workspace(instances: workspace.services) }
    var visibleProcesses: Set<UUID> { runner.active.intersection(workspace.services.map(\.id)) }
    private var loadError: String?

    init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("DBBrewServer"),
         detectBrew: @escaping () -> Brew? = Brew.detect) {
        self.root = root
        self.detectBrew = detectBrew
        do {
            preferences = try AppPreferences.load(from: root)
            network = try preferences.network()
        } catch {
            problem = tr("无法读取 settings.json，请重新保存设置。\n", "Cannot read settings.json. Save your settings again.\n") + error.localizedDescription
        }
        preferences.language.apply()
        do { workspace = try Workspace.load(from: root) }
        catch {
            loadError = tr("无法读取 workspace.json，已停止写入。\n", "Cannot read workspace.json. Saving is disabled.\n") + error.localizedDescription
            problem = loadError
        }
        refresh()
    }

    var rows: [Instance] { workspace.services.filter { page.matches($0.engine) } }
    func savePreferences(_ draft: AppPreferences) throws {
        let saved = try draft.save(to: root)
        let updated = try saved.network()
        let recheck = updated != network || saved.language != preferences.language
        if updated != network {
            catalogs.removeAll()
            network = updated
            refresh()
        }
        saved.language.apply()
        preferences = saved
        if recheck { requestDependencyCheck() }
    }

    func requestDependencyCheck(manual: Bool = false) {
        dependencyReport = nil
        checkingDependencies = false
        requestedCheck = manual
        dependencyRevision &+= 1
    }

    func inspectDependencies() async {
        guard let brew, busy == nil, !Task.isCancelled else { return }
        let revision = dependencyRevision
        checkingDependencies = true
        defer {
            if revision == dependencyRevision { checkingDependencies = false }
        }
        do {
            guard !workspace.services.isEmpty, !Task.isCancelled, revision == dependencyRevision else { return }
            let report = try await brew.dependencyReport(for: configuredServices)
            guard !Task.isCancelled, revision == dependencyRevision else { return }
            dependencyReport = report
            if !report.needsInstall && report.upgrades.isEmpty && report.issues.isEmpty && report.proxyIssue == nil {
                checkingDependencies = false
                if requestedCheck { try await Task.sleep(nanoseconds: 2_500_000_000) }
                if revision == dependencyRevision { dependencyReport = nil }
            }
        } catch is CancellationError {
            return
        } catch {
            if revision == dependencyRevision { problem = error.localizedDescription }
        }
    }

    func installDependencies(_ approved: DependencyReport) {
        guard busy == nil, let brew, approved.needsInstall, approved.proxyIssue == nil else { return }
        guard approved == dependencyReport else {
            problem = tr("依赖计划已变化，请重新检测。", "Dependencies changed. Check again.")
            return
        }
        let snapshot = configuredServices
        requestDependencyCheck()
        task(tr("正在核对依赖…", "Verifying dependencies…"), recheck: true) { [self] in
            let commands = try await brew.confirmedDependencies(approved, for: snapshot)
            for command in commands {
                busy = tr("正在补齐依赖…", "Installing dependencies…")
                try await runner.execute(command, log: installLog, brew: brew,
                                         label: "brew " + command.arguments.joined(separator: " "))
            }
        }
    }

    private var phpRemovals: [URL: PHPRemoval] = [:]

    func refresh() {
        var pending = Set<UUID>()
        for item in workspace.services where item.engine == .nginx && active.contains(item.id) {
            for site in item.sites where site.isEnabled && site.https && !SiteTLS.isTrusted(host: site.host, runtime: runtime(item)) {
                pending.insert(site.id)
            }
        }
        if pending != untrustedSites { untrustedSites = pending }
        brew = network.flatMap { detectBrew()?.configured(network: $0) }
        phpRemovals.removeAll()
        guard let brew else { paths = [:]; return }
        let names = configuredServices.requiredFormulas.union(brew.localFormulas()).union(["mkcert"])
        var local: [String: URL] = [:]
        for name in names.sorted() {
            guard let url = brew.installed(name) else { continue }
            local[name] = url
            // Pin new sites to the selected patch, even for an unversioned Homebrew formula.
            if let pin = PHPVersion.pin(name, at: url), pin != name, brew.installed(pin) == url {
                local[pin] = url
            }
        }
        let referenced = referencedPHP(in: workspace, brew: brew, known: local)
        for php in PHPVersion.installed(in: local) where !referenced.contains(php.prefix) {
            phpRemovals[php.prefix] = PHPRemoval(prefix: php.prefix, root: root, brew: brew)
        }
        paths = local
    }
    var catalogs: [Engine: VersionCatalog] = [:]
    func formulas(for engine: Engine) -> [String] {
        var seen = Set<URL>()
        return paths.keys.filter { Brew.family($0) == engine.rawValue }
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .filter { key in paths[key].map { seen.insert($0).inserted } ?? false }
    }
    // Include stopped services and disabled sites. Resolve each stored
    // reference (including legacy UUIDs and unpinned aliases) to its real keg.
    private func referencedPHP(in workspace: Workspace, brew: Brew, known: [String: URL] = [:]) -> Set<URL> {
        let sites = workspace.instances.filter { $0.engine == .nginx }.flatMap(\.sites)
        let names = Set(sites.compactMap { workspace.phpFormula($0.php) })
        return Set(names.compactMap { known[$0] ?? brew.installed($0) })
    }

    func phpRemoval(for php: PHPVersion) -> PHPRemoval? {
        guard loadError == nil, !workers.isUsing(php.prefix) else { return nil }
        return phpRemovals[php.prefix]
    }

    func uninstallPHP(_ plan: PHPRemoval) {
        guard busy == nil, let brew else { return }
        requestDependencyCheck()
        task(tr("正在卸载 PHP \(plan.version)…", "Uninstalling PHP \(plan.version)…"), recheck: true) { [self] in
            let saved = try Workspace.load(from: root)
            guard let php = installedPHP.first(where: { $0.prefix == plan.prefix }),
                  phpRemoval(for: php) == plan, brew.installed(php.formula) == plan.prefix,
                  !referencedPHP(in: workspace, brew: brew).contains(plan.prefix),
                  saved == workspace || !referencedPHP(in: saved, brew: brew).contains(plan.prefix)
            else {
                throw Problem(tr("PHP 安装已变化或仍被 HTTP 服务引用，请刷新并检查站点。",
                                 "PHP changed or is still referenced by an HTTP service. Refresh and check your sites."))
            }
            try await runner.uninstallPHP(plan, root: root, brew: brew, log: installLog)
            catalogs[.php] = nil
        }
    }

    var installedPHP: [PHPVersion] { PHPVersion.installed(in: paths) }
    func phpVersion(_ reference: String) -> PHPVersion? {
        guard let formula = workspace.phpFormula(reference), let prefix = paths[formula] else { return nil }
        return installedPHP.first { $0.prefix == prefix }
    }
    func installedSelection(for selection: String) -> PHPVersion? {
        let formula = PHPSourceArchive(urlString: selection)?.formula ?? selection
        guard let prefix = paths[formula] ?? brew?.installed(formula) else { return nil }
        return installedPHP.first { $0.prefix == prefix }
    }
    func make(_ engine: Engine) -> Instance {
        var item = workspace.make(engine, root: root)
        item.formula = formulas(for: engine).first ?? ""
        return item
    }
    func version(_ item: Instance) -> String {
        if let url = paths[item.formula] {
            let version = url.lastPathComponent
            if version.first?.isNumber == true { return version.components(separatedBy: "_")[0] }
        }
        if let value = catalogs[item.engine]?.available.first(where: { $0.formula == item.formula })?.version {
            return value
        }
        return item.formula.contains("@") ? String(item.formula.split(separator: "@").last!) : tr("默认", "Default")
    }
    func runtime(_ item: Instance) -> URL { root.appendingPathComponent("Run/\(item.key)") }
    func log(_ item: Instance) -> URL { runtime(item).appendingPathComponent("service.log") }
    func reveal(_ url: URL) {
        if !NSWorkspace.shared.open(url) { problem = tr("目录尚未创建。首次启动后可用。", "This folder will be available after the first launch.") }
    }
    func missing(for item: Instance) -> String? {
        let names = [item.formula] + item.sites.filter { $0.isEnabled && $0.proxyPort == nil }.compactMap { workspace.phpFormula($0.php) }
            + (item.sites.contains { $0.isEnabled && $0.https } ? ["mkcert"] : [])
        return names.first(where: { paths[$0] == nil })
    }
    func save(_ updated: Workspace) throws {
        if let loadError { throw Problem(loadError) }
        guard busy == nil else { throw Problem(tr("操作进行中，请稍后重试。", "Another operation is in progress. Try again later.")) }
        for existing in workspace.services where active.contains(existing.id) {
            guard updated.services.contains(existing) else { throw Problem(tr("请先停止 \(existing.name)。", "Stop \(existing.name) first.")) }
        }
        try commitWorkspace(updated)
        refresh()
    }

    // Both offline changes and confirmed live reloads must update managed hosts.
    private func commitWorkspace(_ updated: Workspace) throws {
        let oldNames = Set(workspace.services.flatMap(\.sites).map { $0.host.lowercased() })
        try updated.save(to: root)
        workspace = updated
        if Set(updated.services.flatMap(\.sites).map { $0.host.lowercased() }) != oldNames {
            scheduleHostsSync()
        }
        requestDependencyCheck()
    }
    // Serialize edits separately from installation. The editor can save a new site
    // and immediately begin installing Nginx without dropping either operation.
    func scheduleHostsSync() {
        guard portState == .granted, loadError == nil,
              FileManager.default.fileExists(atPath: root.appendingPathComponent("workspace.json").path) else { return }
        hostsRevision &+= 1
        let revision = hostsRevision
        let previous = hostsJob
        hostsJob = Task { [weak self] in
            await previous?.value
            guard let self, self.hostsRevision == revision, self.portState == .granted else { return }
            defer { if self.hostsRevision == revision { self.hostsJob = nil } }
            do { try await self.hostsWriter(self.workspace.services.flatMap(\.sites)) }
            catch {
                if self.hostsRevision == revision { self.problem = error.localizedDescription }
            }
        }
    }

    func syncConfiguredHosts() async throws {
        if let loadError { throw Problem(loadError) }
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("workspace.json").path) else { return }
        await hostsJob?.value
        try await hostsWriter(workspace.services.flatMap(\.sites))
    }

    func syncHostsFromMenu() {
        guard busy == nil else { return }
        guard portState == .granted else {
            pendingWeb = nil
            showPortPrompt = true
            return
        }
        task(tr("正在同步站点域名…", "Syncing site domains…")) { try await self.syncConfiguredHosts() }
    }

    func remove(_ item: Instance) {
        do { try save(Workspace(instances: workspace.instances.filter { $0.id != item.id })) }
        catch { problem = error.localizedDescription }
    }
    func poll() {
        guard busy == nil else { return }
        let running = runner.active
        let failed = workers.failedOwners(running: running)
        if !failed.isEmpty || workers.needsCleanup(running: running) {
            task(tr("正在清理已退出的服务…", "Cleaning up stopped services…")) { [self] in
                for web in workspace.services where failed.contains(web.id) { try await runner.stop(web) }
                try await workers.releaseUnused()
                problem = failed.isEmpty
                    ? tr("HTTP 服务意外退出，请检查运行日志。", "An HTTP service exited unexpectedly. Check its log.")
                    : tr("PHP 意外退出，相关 HTTP 服务已停止。", "PHP exited unexpectedly. Affected HTTP services stopped.")
            }
            return
        }
        if let stopped = workspace.services.first(where: { active.contains($0.id) && !running.contains($0.id) }) {
            problem = tr("\(stopped.name) 已退出，请检查运行日志。", "\(stopped.name) exited. Check the service log.")
        }
        let visible = visibleProcesses
        if active != visible { active = visible }
    }

    private func task(_ title: String, log: URL? = nil, recheck: Bool = false, run: @escaping () async throws -> Void) {
        guard busy == nil else { return }
        let revision = dependencyRevision
        busy = title
        operationLog = log
        Task {
            defer {
                active = visibleProcesses
                busy = nil
                refresh()
                if recheck || revision != dependencyRevision {
                    requestDependencyCheck(manual: recheck)
                }
            }
            do { try await run() }
            catch { problem = error.localizedDescription }
        }
    }

    func perform(_ request: Request) {
        guard busy == nil else { return }
        guard let brew else { problem = tr("未找到本机 Homebrew。", "Homebrew was not found."); return }
        let installing: Bool
        if case .install = request { installing = true; requestDependencyCheck() }
        else { installing = false }
        task(tr(request.action + "中…", "Working…"), recheck: installing) { [self] in
            switch request {
            case .install(let selection):
                let name = PHPSourceArchive(urlString: selection)?.formula ?? selection
                busy = tr("正在检查 \(name)", "Checking \(name)")
                let newPHP = Brew.family(name) == "php" && brew.installed(name) == nil
                let commands = try await brew.protectedInstallationPlan(selection)
                for command in commands {
                    busy = tr("正在安装 \(name)", "Installing \(name)")
                    try await runner.execute(command, log: currentLog, brew: brew,
                                             label: "brew " + command.arguments.joined(separator: " ")) {
                        self.busy = $0
                    }
                }
                guard let installed = brew.installed(name) else { throw Problem(tr("未找到与 \(name) 匹配的程序。请查看 Homebrew 日志。", "No matching executable found for \(name). Check the Homebrew log.")) }
                if newPHP, let command = commands.last {
                    try PHPRemoval.recordInstall(command, prefix: installed, root: root)
                }
            case let .trust(serviceID, siteID, host):
                guard let service = workspace.services.first(where: { $0.id == serviceID && $0.engine == .nginx }),
                      runner.active.contains(serviceID),
                      service.sites.contains(where: { $0.id == siteID && $0.host == host && $0.isEnabled && $0.https }) else {
                    throw Problem(tr("请先启动对应的 HTTPS 站点。", "Start this HTTPS site first."))
                }
                let dir = runtime(service)
                if SiteTLS.isTrusted(host: host, runtime: dir) { return }
                let command = try SiteTLS.trustCommand(host: host, runtime: dir)
                try await runner.execute(command, log: log(service), brew: brew, label: "SSL · " + host)
                guard SiteTLS.isTrusted(host: host, runtime: dir) else {
                    throw Problem(tr("尚未信任 \(host) 的站点证书。", "The certificate for \(host) is not trusted."))
                }
            }
        }
    }

    func saveSite(_ site: Site, replacing original: Site, in serviceID: UUID) async throws {
        try await changeSite(site, replacing: original, in: serviceID)
    }

    func addSite(_ site: Site, in serviceID: UUID) async throws {
        try await changeSite(site, replacing: nil, in: serviceID)
    }

    func removeSite(_ site: Site, in serviceID: UUID) async throws {
        // Only remove the virtual host from the workspace. The document root
        // may be shared, missing, or a symlink to another project.
        try await changeSite(nil, replacing: site, in: serviceID)
    }

    private func changeSite(_ draft: Site?, replacing original: Site?, in serviceID: UUID) async throws {
        let stale = Problem(tr("站点已更改，请重新打开。", "The site changed. Reopen it to continue."))
        guard busy == nil, let previous = workspace.services.first(where: { $0.id == serviceID && $0.engine == .nginx }),
              let service = workspace.instances.firstIndex(where: { $0.id == serviceID }) else { throw stale }
        var next = workspace
        var sites = previous.sites
        var updated = next.instances[service]
        if let original {
            guard let index = sites.firstIndex(where: { $0.id == original.id }),
                  sites[index] == original || updated.sites[index] == original else { throw stale }
            if var draft {
                guard draft.id == original.id else { throw stale }
                draft.isEnabled = original.isEnabled
                if draft.php == original.php { draft.php = updated.sites[index].php }
                sites.remove(at: index)
                updated.sites[index] = try checkedSite(draft, alongside: sites)
            } else {
                updated.sites.remove(at: index)
            }
        } else if let draft {
            guard !sites.contains(where: { $0.id == draft.id }) else { throw stale }
            updated.sites.append(try checkedSite(draft, alongside: sites))
        } else { throw stale }
        guard updated != next.instances[service] else { return }
        next.instances[service] = updated
        guard runner.active.contains(serviceID) else { try save(next); return }
        guard let resolved = next.services.first(where: { $0.id == serviceID }) else { throw stale }
        busy = draft == nil ? tr("正在移除站点…", "Removing site…") : tr("正在保存站点…", "Saving site…")
        operationLog = log(previous)
        let revision = dependencyRevision
        defer {
            active = visibleProcesses
            busy = nil
            refresh()
            if revision != dependencyRevision { requestDependencyCheck() }
        }
        try await reloadSites(previous: previous, updated: resolved, next: next)
    }

    private func checkedSite(_ input: Site, alongside siblings: [Site]) throws -> Site {
        var site = input
        site.host = site.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        site.root = (site.root as NSString).expandingTildeInPath
        guard !siblings.contains(where: { $0.host.lowercased() == site.host }) else {
            throw Problem(tr("当前 HTTP 服务已有此域名。", "This domain is already in use by the HTTP service."))
        }
        guard site.php != "pending" else {
            throw Problem(tr("请先安装并选择 PHP 版本。", "Install and select a PHP version first."))
        }
        // Unrelated projects may be offline when editing a stopped service.
        try Web.validate([site])
        return site
    }

    func missingToStart(_ site: Site, in service: Instance) -> String? {
        let running = active.contains(service.id)
        if running && site.isEnabled { return nil }
        var candidate = service
        if running { candidate.sites = [site] }
        guard let index = candidate.sites.firstIndex(where: { $0.id == site.id }) else { return nil }
        candidate.sites[index].isEnabled = true
        return missing(for: candidate)
    }

    // The row button reflects actual serving state. The separate startup
    // preference remains editable while the service is stopped.
    func toggleSite(_ siteID: UUID, in serviceID: UUID) {
        guard busy == nil, let service = workspace.services.first(where: { $0.id == serviceID && $0.engine == .nginx }),
              let site = service.sites.first(where: { $0.id == siteID }) else { return }
        if runner.active.contains(serviceID) {
            setSiteEnabled(!site.isEnabled, siteID: siteID, in: serviceID)
        } else {
            start(service, restarting: false, enabling: site.isEnabled ? nil : siteID)
        }
    }

    // Edit the original record to preserve legacy PHP references on disk.
    func setSiteEnabled(_ enabled: Bool, siteID: UUID, in serviceID: UUID) {
        guard busy == nil,
              let service = workspace.instances.firstIndex(where: { $0.id == serviceID && $0.engine == .nginx }),
              let index = workspace.instances[service].sites.firstIndex(where: { $0.id == siteID }) else { return }
        let site = workspace.instances[service].sites[index]
        guard enabled != site.isEnabled else { return }
        var next = workspace
        next.instances[service].sites[index].isEnabled = enabled
        guard runner.active.contains(serviceID) else {
            do { try save(next) } catch { problem = error.localizedDescription }
            return
        }
        guard let previous = workspace.services.first(where: { $0.id == serviceID }),
              let updated = next.services.first(where: { $0.id == serviceID }) else { return }
        let title = enabled ? tr("正在启动 \(site.host)", "Starting \(site.host)")
                            : tr("正在停止 \(site.host)", "Stopping \(site.host)")
        task(title, log: log(previous)) { [self] in
            try await reloadSites(previous: previous, updated: updated, next: next)
        }
    }

    private func prepareWeb(_ item: Instance, workspace: Workspace, prefix: URL, brew: Brew,
                            reloading: Bool = false) async throws -> (plan: LaunchPlan, ports: Set<Int>) {
        try Web.validate(item.sites)
        let ports = try await workers.acquire(for: item, in: workspace, brew: brew) { operationLog = $0 }
        operationLog = log(item)
        let plan = try Web.nginx(prefix: prefix, runtime: runtime(item), sites: item.sites, http: item.port,
                                 https: item.tlsPort, phpPorts: ports,
                                 mkcert: brew.installed("mkcert")?.appendingPathComponent("bin/mkcert"),
                                 reloading: reloading)
        return (plan, Set(ports.values))
    }

    private func reloadSites(previous: Instance, updated: Instance, next: Workspace) async throws {
        if let loadError { throw Problem(loadError) }
        try next.validate()
        guard let brew, let prefix = brew.installed(updated.formula) else {
            throw Problem(tr("未找到 \(updated.formula)。", "Could not find \(updated.formula)."))
        }
        let added = updated.listeningPorts.filter { !previous.listeningPorts.contains($0) }
        // A running master cannot receive a new privileged socket via SIGHUP.
        // Ordinary edits, including removal of the last TLS site, reload in place.
        let restart = !added.isEmpty && PortAccess.needsHelp(updated)
        if restart {
            guard await PortAccess.authorized() else {
                throw Problem(tr("请在设置中授权本机站点端口后重试。", "Allow local site ports in Settings and retry."))
            }
        } else {
            try Loopback.check(added)
        }
        let config = runtime(previous).appendingPathComponent("nginx.conf")
        let original = try Data(contentsOf: config)
        let oldPorts = workers.ownedPorts(by: previous.id)
        let newPorts: Set<Int>
        var wroteConfig = false
        var sentReload = false
        var restartCommand: Command?
        do {
            let candidate = try await prepareWeb(updated, workspace: next, prefix: prefix, brew: brew, reloading: true)
            wroteConfig = true
            newPorts = candidate.ports
            for command in candidate.plan.setup {
                try await runner.execute(command, log: log(updated), brew: brew)
            }
            if restart {
                // Retain old PHP workers until the replacement has been accepted.
                try await runner.stop(previous)
                restartCommand = candidate.plan.run
                let check = Command(candidate.plan.run.executable, candidate.plan.run.arguments + ["-t"])
                try await runner.start(updated, plan: LaunchPlan(setup: [check], run: candidate.plan.run),
                                       log: log(updated), brew: brew)
            } else {
                sentReload = true
                try await runner.reloadNginx(updated)
            }
            try commitWorkspace(next)
        } catch {
            do {
                if wroteConfig { try original.write(to: config, options: .atomic) }
                if let restartCommand {
                    try await runner.stop(updated)
                    try await runner.start(previous, plan: LaunchPlan(run: restartCommand), log: log(previous), brew: brew)
                } else if sentReload {
                    do { try await runner.reloadNginx(previous) }
                    catch {
                        // Rolling back the last TLS removal can require a new
                        // inherited socket, even though the removal did not.
                        guard previous.listeningPorts != updated.listeningPorts else { throw error }
                        try await runner.stop(updated)
                        try await launch(previous)
                    }
                }
            } catch {
                // If neither configuration can be confirmed, don't leave a
                // potentially disabled domain serving with an unknown state.
                try await stopManaged(previous)
                throw Problem(tr("站点配置恢复失败，已停止 \(previous.name)。请检查运行日志。",
                                 "Site rollback failed. \(previous.name) was stopped. Check the service log."))
            }
            try await workers.retain(oldPorts, for: previous.id)
            throw error
        }
        try await workers.retain(newPorts, for: updated.id)
    }

    func launch(_ item: Instance) async throws {
        guard !runner.active.contains(item.id), item.engine != .php else { return }
        guard let brew else { throw Problem(tr("未找到本机 Homebrew。", "Homebrew was not found.")) }
        try workspace.validate()
        guard let prefix = brew.installed(item.formula) else {
            throw Problem(tr("请先安装 \(item.formula)。", "Install \(item.formula) first."))
        }
        try await ServiceGuard.waitForPreviousRun(log: log(item))
        if item.engine != .nginx { try Loopback.check(item.listeningPorts) }
        let dir = runtime(item)
        do {
            let plan: LaunchPlan
            switch item.engine {
            case .nginx:
                plan = try await prepareWeb(item, workspace: workspace, prefix: prefix, brew: brew).plan
            default:
                plan = try DatabaseProfile(item: item, runtime: dir).prepare(prefix: prefix)
            }
            try await runner.start(item, plan: plan, log: log(item), brew: brew)
        } catch {
            try await runner.stop(item)
            if item.engine == .nginx { try await workers.releaseUnused() }
            throw error
        }
    }

    private func stopManaged(_ item: Instance) async throws {
        try await runner.stop(item)
        if item.engine == .nginx { try await workers.releaseUnused() }
    }

    func shutdown() async throws {
        defer { active = visibleProcesses }
        await hostsJob?.value
        var failure: Error?
        for item in workspace.services.sorted(by: { $0.engine == .nginx && $1.engine != .nginx }) {
            do { try await runner.stop(item) } catch { failure = error }
        }
        try await workers.releaseUnused()
        if let failure { throw failure }
    }

    func start(_ item: Instance) { start(item, restarting: false) }
    func restart(_ item: Instance) { start(item, restarting: true) }

    func start(_ requested: Instance, restarting: Bool, enabling siteID: UUID? = nil) {
        guard busy == nil, let item = workspace.services.first(where: { $0.id == requested.id }) else { return }
        if item.engine == .nginx && portState.needsApproval && PortAccess.needsHelp(item) {
            pendingWeb = (item, restarting, siteID)
            showPortPrompt = true
            return
        }
        let title = restarting ? tr("正在重启 \(item.name)", "Restarting \(item.name)")
                               : tr("正在启动 \(item.name)", "Starting \(item.name)")
        task(title, log: log(item)) { [self] in
            if item.engine == .nginx && portState == .granted {
                // A failed hosts update must not take down a working service.
                try await syncConfiguredHosts()
            }
            if restarting { try await stopManaged(item) }
            guard let siteID else { try await launch(item); return }
            guard item.engine == .nginx, !runner.active.contains(item.id),
                  let service = workspace.instances.firstIndex(where: { $0.id == item.id }),
                  let index = item.sites.firstIndex(where: { $0.id == siteID }) else {
                throw Problem(tr("站点已更改，请重试。", "The site changed. Try again."))
            }
            var next = workspace
            next.instances[service].sites[index].isEnabled = true
            var candidate = item
            candidate.sites[index].isEnabled = true
            try await launch(candidate)
            do { try commitWorkspace(next) }
            catch {
                try await stopManaged(candidate)
                throw error
            }
        }
    }

    func stop(_ item: Instance) {
        guard item.engine != .php else { return }
        task(tr("正在停止 \(item.name)", "Stopping \(item.name)"), log: log(item)) { try await self.stopManaged(item) }
    }
}
