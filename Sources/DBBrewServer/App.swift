import SwiftUI
import BrewCore

@main
struct Entry {
    @MainActor static func main() throws {
        // Packaging checks the actual sealed binary and helper. This mode never
        // sends the generated authorization request to the operating system.
        if CommandLine.arguments.dropFirst().first == "--verify-port-bundle" {
            try ServiceGuard.verifyInstallation()
            _ = try PortInstaller.command(remove: false)
            print("Verified port helper and application CDHash", try PortInstaller.signature())
            return
        }
        // Upgrade a running installation without launching a second service manager.
        // Use only the signed bundle and the already saved sites, never CLI-supplied hosts.
        if Array(CommandLine.arguments.dropFirst()) == ["--setup-sites"] {
            Task {
                do {
                    let store = Store.shared
                    let sites = store.workspace.services.flatMap(\.sites)
                    guard !sites.isEmpty else { throw Problem(tr("没有已保存的站点。", "No saved sites.")) }
                    _ = try Web.hosts(existing: String(contentsOfFile: "/private/etc/hosts", encoding: .utf8), sites: sites)
                    await store.checkPortAccess()
                    if store.portState == .granted { try await store.syncConfiguredHosts() }
                    else { try await store.changePortAccess(.grant) }
                    print("Synced", Set(sites.map { $0.host.lowercased() }).count, "site domains")
                    exit(0)
                } catch is CancellationError { print("Canceled"); exit(2) }
                catch { print(error.localizedDescription); exit(1) }
            }
            RunLoop.main.run()
            return
        }
        #if DEBUG
        if CommandLine.arguments.dropFirst().first == "--check-mirrors" {
            Task {
                let mirrors = BrewMirror.presets
                var results: [String: MirrorProbe.Result] = [:]
                do {
                    try await MirrorProbe().check(.init(mirrors: mirrors, proxy: BrewProxy(), refresh: 0)) {
                        results[$0] = $1
                    }
                    for mirror in MirrorProbe.sorted(mirrors, by: results) {
                        guard let row = results[mirror.id] else { exit(1) }
                        print(mirror.id, row.milliseconds, "ms API", row.api, "bottle", row.bottle)
                    }
                    if CommandLine.arguments.contains("--render-ui") {
                        try Gallery.render(mirrorResults: results)
                    }
                    exit(results.values.contains(where: \.available) ? 0 : 1)
                } catch { print(error); exit(1) }
            }
            RunLoop.main.run()
            return
        }
        if CommandLine.arguments.dropFirst().first == "--test-store" {
            Task {
                do {
                    try await StoreAcceptance.test(phpVersion: CommandLine.arguments.dropFirst(2).first ?? "8.6.1")
                    exit(0)
                } catch {
                    print(error.localizedDescription)
                    exit(1)
                }
            }
            RunLoop.main.run()
            return
        }
        if CommandLine.arguments.dropFirst().first == "--check-catalog" {
            Task {
                guard let brew = Brew.detect() else { exit(1) }
                var failed = false
                for engine in Engine.allCases {
                    do {
                        let names = try await brew.search(engine)
                        let found = try await brew.details(names, for: engine)
                        let extra = engine == .mongodb ? (try? await RemoteVersions.fetch(for: engine)) ?? [] : []
                        guard !found.isEmpty || !extra.isEmpty else { throw Problem("No available versions") }
                        print("CATALOG", engine.title, found.map { $0.formula + " " + ($0.version ?? "") }, extra.map(\.formula))
                    } catch {
                        print("FAIL", engine.title, error.localizedDescription)
                        failed = true
                    }
                    fflush(stdout)
                }
                exit(failed ? 1 : 0)
            }
            RunLoop.main.run()
            return
        }
        if CommandLine.arguments.dropFirst().first == "--smoke" {
            Task {
                do {
                    try await Acceptance.test(Array(CommandLine.arguments.dropFirst(2)))
                    exit(0)
                } catch {
                    print(error.localizedDescription)
                    exit(1)
                }
            }
            RunLoop.main.run()
            return
        }
        if CommandLine.arguments.dropFirst().first == "--test-install" {
            let names = Array(CommandLine.arguments.dropFirst(2))
            guard let brew = Brew.detect(), !names.isEmpty, names.allSatisfy({
                PHPSourceArchive(urlString: $0) != nil || Brew.formulas.contains($0) || (!$0.contains("/") && Brew.family($0) != nil)
            })
            else { throw Problem("Expected a local brew and supported service names") }
            Task {
                let runner = Runner()
                var failed = false
                for name in names {
                    let target = PHPSourceArchive(urlString: name)?.formula ?? name
                    let log = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                        .appendingPathComponent(".build/acceptance/\(target).install.log")
                    do {
                        let plan = try await brew.protectedInstallationPlan(name)
                        guard !plan.contains(where: { $0.arguments.first == "extract" }) else {
                            throw Problem("Expected a current distribution. Skipped history download.")
                        }
                        for command in plan {
                            let title = "brew " + command.arguments.joined(separator: " ")
                            print(title)
                            fflush(stdout)
                            try await runner.execute(command, log: log, brew: brew, label: title)
                        }
                        guard let dir = brew.installed(target) else { throw Problem("Missing service after install") }
                        print(plan.isEmpty ? "REUSED" : "INSTALLED", name, dir.path)
                    } catch {
                        print("FAIL", name, error.localizedDescription)
                        failed = true
                    }
                    fflush(stdout)
                }
                exit(failed ? 1 : 0)
            }
            RunLoop.main.run()
            return
        }
        if CommandLine.arguments.contains("--render-ui") {
            try Gallery.render()
            return
        }
        if CommandLine.arguments.contains("--check-dependencies") {
            let store = Store.shared
            Task {
                await store.inspectDependencies()
                let report = store.dependencyReport
                print("Affected", report?.affected ?? [])
                print("Install", report?.installs ?? [])
                print("Upgrade", report?.upgrades ?? [])
                print("Reuse", report?.reused ?? [])
                print("Skipped", report?.issues ?? [])
                if let issue = report?.proxyIssue ?? store.problem { print(issue) }
                exit(store.problem == nil && store.brew != nil ? 0 : 1)
            }
            RunLoop.main.run()
            return
        }
        #endif
        DBBrewServerApp.main()
    }
}

struct DBBrewServerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = Store.shared
    var body: some Scene {
        // A WindowGroup keeps the menu-bar app alive after its last window closes.
        // A single value lets Open bring the existing workspace forward.
        WindowGroup("DB Brew Server", id: "main", for: String.self) { _ in
            ContentView(store: store)
                .background(MainWindowReference())
                .environment(\.locale, store.preferences.language.locale)
                .preferredColorScheme(store.preferences.appearance.scheme)
                .ignoresSafeArea(.container, edges: .top)
                .task(id: store.dependencyRevision) { await store.inspectDependencies() }
        } defaultValue: { "main" }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appTermination) {
                Button(tr("退出 DB Brew Server", "Quit DB Brew Server")) { delegate.quitFromMenu() }
                    .keyboardShortcut("q").disabled(store.busy != nil)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 930, height: 590)
        .windowResizability(.contentMinSize)
        Settings {
            SettingsView(store: store)
                .environment(\.locale, store.preferences.language.locale)
                .preferredColorScheme(store.preferences.appearance.scheme)
        }
        MenuBarExtra("DB Brew Server", systemImage: "cylinder.split.1x2") {
            Tray(store: store, quit: { delegate.quitFromMenu() })
                .environment(\.locale, store.preferences.language.locale)
        }
    }
}

/// Give AppKit a neutral initial responder without adding a stop to the Tab loop.
/// Otherwise keyboard navigation focuses the first SwiftUI button on launch.
struct InitialWindowFocus: NSViewRepresentable {
    final class Anchor: NSView {
        override var acceptsFirstResponder: Bool { true }
        override var canBecomeKeyView: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            guard let window else { return }
            window.initialFirstResponder = self
            center.addObserver(self, selector: #selector(resetFocus(_:)),
                               name: NSWindow.willCloseNotification, object: window)
        }

        // A reused window keeps its last responder. Leave active windows alone.
        @objc private func resetFocus(_ notification: Notification) {
            window?.makeFirstResponder(self)
        }
    }

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.focusRingType = .none
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) {}
}

/// SwiftUI on macOS 13 can create a duplicate when opening a recently
/// restored WindowGroup. Track only the workspace, never a settings panel.
struct MainWindowReference: NSViewRepresentable {
    final class Anchor: NSView {
        static weak var current: NSWindow?

        static func showInDock() {
            if NSApp.activationPolicy() == .accessory { NSApp.setActivationPolicy(.regular) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            guard let window else { return }
            Self.current = window
            Self.showInDock()
            center.addObserver(self, selector: #selector(workspaceWillClose(_:)),
                               name: NSWindow.willCloseNotification, object: window)
        }

        // Only a real workspace close changes Dock presence. Miniaturizing,
        // hiding the app and closing auxiliary windows keep the Dock entry.
        @objc private func workspaceWillClose(_ notification: Notification) {
            guard let closing = notification.object as? NSWindow, closing === Self.current else { return }
            Self.current = nil
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}
}

private struct Tray: View {
    @ObservedObject var store: Store
    let quit: () -> Void
    @Environment(\.openWindow) private var openWindow
    @MainActor private func openMain() {
        MainWindowReference.Anchor.showInDock()
        if let main = MainWindowReference.Anchor.current, main.isVisible || main.isMiniaturized {
            if main.isMiniaturized { main.deminiaturize(nil) }
            main.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main", value: "main")
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    var body: some View {
        Button(tr("打开 DB Brew Server", "Open DB Brew Server"), action: openMain)
        Divider()
        ForEach(store.workspace.services) { item in
            let active = store.active.contains(item.id)
            let action = active ? tr("停止", "Stop") : tr("启动", "Start")
            Button("\(action) \(item.name) · \(String(item.port))") {
                if active { store.stop(item) } else { store.start(item) }
                if store.showPortPrompt { openMain() }
            }.disabled(store.busy != nil || (!active && store.missing(for: item) != nil))
        }
        Divider()
        Button(tr("退出", "Quit"), action: quit)
            .keyboardShortcut("q").disabled(store.busy != nil)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store: Store
    private var monitor: Task<Void, Never>?

    override convenience init() { self.init(store: .shared) }
    init(store: Store) {
        self.store = store
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        beginMonitoring()
        Task { [store] in
            await store.checkPortAccess(atLaunch: true)
            // An explicit launch can resume one saved HTTP service. Arguments
            // never create sites or supply addresses to the privileged helper.
            let args = CommandLine.arguments
            guard args.count == 3, args[1] == "--start-site" else { return }
            let matches = store.workspace.services.filter { item in
                item.engine == .nginx && item.sites.contains { $0.host.lowercased() == args[2].lowercased() }
            }
            store.page = .http
            if matches.count == 1 {
                if store.showPortPrompt { store.pendingWeb = (matches[0], false, nil) }
                else { store.start(matches[0]) }
            } else {
                store.problem = tr("请在 HTTP 服务中选择唯一的已保存站点。", "Choose a unique saved site under HTTP Services.")
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func beginMonitoring() {
        guard monitor == nil else { return }
        monitor = Task { [store] in
            while !Task.isCancelled {
                store.poll()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    func finishMonitoring() {
        monitor?.cancel()
        monitor = nil
    }

    func applicationWillTerminate(_ notification: Notification) { finishMonitoring() }

    // An explicit menu action can drain the services before asking AppKit
    // to quit. This avoids entering a modal termination loop inside a menu
    // callback while our MainActor still needs to finish asynchronous work.
    func quitFromMenu() {
        let result = requestTermination { [store] ready in
            guard ready else { return }
            store.busy = nil
            NSApp.terminate(nil)
        }
        if result == .terminateNow { NSApp.terminate(nil) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        requestTermination { sender.reply(toApplicationShouldTerminate: $0) }
    }

    func requestTermination(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        guard store.busy == nil else { NSSound.beep(); return .terminateCancel }
        guard !store.runner.active.isEmpty || store.hostsJob != nil else { return .terminateNow }
        store.busy = tr("正在停止服务", "Stopping services")
        Task { [store] in
            do {
                try await store.shutdown()
                reply(true)
            } catch {
                store.busy = nil
                store.problem = error.localizedDescription
                reply(false)
            }
        }
        return .terminateLater
    }
}
