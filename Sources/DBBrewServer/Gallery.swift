#if DEBUG
import SwiftUI
import BrewCore

// Local design snapshots. No services or changes to the user's workspace.
@MainActor enum Gallery {
    static func render(mirrorResults: [String: MirrorProbe.Result] = [:]) throws {
        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Preview")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let prefix = URL(fileURLWithPath: "/opt/homebrew", isDirectory: true)
        let brew = Brew(executable: prefix.appendingPathComponent("bin/brew"))
        @MainActor func previewStore() -> Store {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let store = Store(root: root, detectBrew: { nil })
            store.brew = brew
            store.portState = .pending
            return store
        }
        let store = previewStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        @discardableResult
        func add(_ engine: Engine, _ name: String, _ formula: String, _ version: String, _ port: Int, _ running: Bool, _ sites: [Site] = []) -> Instance {
            var item = Instance(engine: engine, name: name, port: port, directory: engine.usesDataDirectory ? "/Volumes/Data/\(name)" : "")
            item.formula = formula
            item.sites = sites
            store.workspace.instances.append(item)
            store.paths[formula] = prefix.appendingPathComponent("Cellar/\(formula)/\(version)")
            if running { store.active.insert(item.id) }
            return item
        }
        let db = add(.mysql, "MySQL", "mysql@8.4", "8.4.6", 3306, true)
        add(.postgresql, "PostgreSQL", "postgresql@17", "17.5", 5432, true)
        let redis = add(.redis, "Redis", "redis", "8.0.2", 6379, true)
        let mongo = add(.mongodb, "MongoDB", "mongodb-community", "8.0.9", 27017, false)
        add(.mariadb, "MariaDB", "mariadb", "11.4.7", 3307, false)
        add(.memcached, "Memcached", "memcached", "1.6.38", 11211, false)
        for version in ["8.6.1", "8.6.0", "8.5.12"] {
            store.paths["php@" + version] = prefix.appendingPathComponent("Cellar/dbbrew-php@\(version)/\(version)")
        }
        let web = add(.nginx, "Nginx", "nginx", "1.28.0", 80, true, [
            Site(host: "shop.test", root: "~/Sites/shop/public", php: "php@8.5.12", https: true,
                 indexFiles: "index.php index.html", rewriteRules: "rewrite ^/article/([0-9]+)$ /index.php?id=$1 last;\ntry_files $uri $uri/ /index.php?$query_string;"),
            Site(host: "docs.test", root: "~/Sites/docs", php: "", isEnabled: false),
            Site(host: "api.shop.test", root: "~/Sites/api/public", php: "php@8.6.1", https: true)
        ])
        add(.nginx, "Nginx Dev", "nginx@1.26.3", "1.26.3", 8080, false, [
            Site(host: "studio.test", root: "~/Sites/studio", php: ""),
            Site(host: "assets.studio.test", root: "", php: "", proxyPort: 3000, isEnabled: false)
        ])
        func write<V: View>(_ name: String, _ view: V, dark: Bool) throws {
            let theme = NSAppearance(named: dark ? .darkAqua : .aqua)
            NSApp.appearance = theme
            let content = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light))
            content.appearance = theme
            let size = content.fittingSize
            let bounds = NSRect(x: 0, y: 0, width: ceil(size.width), height: ceil(size.height))
            let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = theme
            window.contentView = content
            content.frame = bounds
            content.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            guard let rep = content.bitmapImageRepForCachingDisplay(in: bounds) else { throw Problem("无法渲染窗口") }
            content.cacheDisplay(in: bounds, to: rep)
            let file = name + (dark ? "-Dark.png" : ".png")
            try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(file))
        }
        store.untrustedSites = [web.sites[2].id]
        let local = previewStore()
        local.page = .http
        local.paths = store.paths
        var localWeb = web
        localWeb.sites = [Site(host: "localhost.php", root: "/Volumes/coder/www/localhost/localhost.php", php: "php@8.5.12", https: true)]
        local.workspace = Workspace(instances: [localWeb])
        local.paths["mkcert"] = prefix.appendingPathComponent("Cellar/mkcert/1.4.4")
        local.paths["nginx"] = prefix.appendingPathComponent("Cellar/nginx/1.31.11")
        let fresh = previewStore()
        let customized = previewStore()
        defer { try? FileManager.default.removeItem(at: customized.root) }
        var example = AppPreferences()
        example.mirrorID = "tuna"
        example.language = .english
        example.proxy.enabled = true
        try customized.savePreferences(example)
        customized.brew = brew
        var data = VersionCatalog()
        data.available = [("php", "8.6.0"), ("php@8.5", "8.5.13"), ("php@8.4", "8.4.28"),
                          ("php@8.3", "8.3.37"), ("php@8.2", "8.2.36"), ("php@8.1", "8.1.34")].map { VersionEntry(formula: $0, version: $1) }
        data.extra = ["8.6.1", "8.5.12", "8.5.11"].map { VersionEntry(formula: "php@" + $0, version: $0) }
        fresh.catalogs[.php] = data
        let sourceMenu = VersionMenu(store: fresh, engine: .php, selected: "", snapshot: data, installOnly: true,
                                     query: "https://www.php.net/distributions/php-7.4.33.tar.gz") { _ in }
        var mem = fresh.make(.memcached)
        mem.formula = "memcached"
        let dependencies = DependencyReport(installs: ["libevent"], affected: ["memcached"],
                                            issues: ["php@8.5.12 · 本机尚无匹配此版本的公式"],
                                            reused: ["openssl@3", "ca-certificates"])
        let protected = DependencyReport(installs: ["libevent"], upgrades: ["openssl@3"],
                                         affected: ["memcached"], reused: ["ca-certificates", "pkgconf"])
        for dark in [false, true] {
            AppLanguage.chinese.apply()
            try write("Dependencies", DependencySheet(report: dependencies, install: {}, recheck: {}), dark: dark)
            try write("Dependencies-Protected", DependencySheet(report: protected, install: {}, recheck: {}), dark: dark)
            if !mirrorResults.isEmpty {
                try write("Mirrors", MirrorList(selection: "default", mirrors: BrewMirror.presets, results: mirrorResults), dark: dark)
            }
            try write("Settings", SettingsView(store: fresh), dark: dark)
            try write("Mirror", MirrorEditor(draft: BrewMirror(), isNew: true) { _ in }, dark: dark)
            for (page, name) in [(SectionID.database, "Databases"), (.http, "HTTP"), (.php, "PHP")] {
                store.page = page
                try write(name, ContentView(store: store).frame(width: 930, height: 590), dark: dark)
            }
            local.active = [localWeb.id]
            try write("HTTP-Local", ContentView(store: local).frame(width: 930, height: 590), dark: dark)
            local.active = []
            var stopped = localWeb
            stopped.sites[0].isEnabled = false
            local.workspace = Workspace(instances: [stopped])
            try write("HTTP-Stopped", ContentView(store: local).frame(width: 930, height: 590), dark: dark)
            try write("Site-Editor", SiteEditor(store: local, target: .init(service: localWeb, site: localWeb.sites[0])), dark: dark)
            var empty = localWeb
            empty.sites = []
            local.workspace = Workspace(instances: [empty])
            try write("HTTP-Empty", ContentView(store: local).frame(width: 840, height: 520), dark: dark)
            local.workspace = Workspace(instances: [localWeb])
            if let version = store.installedPHP.first(where: { $0.version == "8.5.12" }) {
                try write("PHP-Extensions", PHPExtensions(store: store, php: version, sample: true), dark: dark)
                try write("PHP-Ini", PHPIniEditor(store: store, php: version, sample: true), dark: dark)
            }
            fresh.page = .database
            try write("Start", ContentView(store: fresh).frame(width: 930, height: 590), dark: dark)
            fresh.page = .http
            try write("HTTP-Start", ContentView(store: fresh).frame(width: 930, height: 590), dark: dark)
            try write("Database-Editor", Editor(store: store, draft: db), dark: dark)
            try write("Database-Config", DatabaseConfigurationEditor(store: store, item: db, file: store.databaseProfile(db).config!), dark: dark)
            try write("Database-Account", DatabaseAccountEditor(store: store, item: db, login: .initial(.mysql)), dark: dark)
            try write("Redis-Account", DatabaseAccountEditor(store: store, item: redis, login: .init(mode: .account, username: "developer")), dark: dark)
            try write("Redis-Password", DatabaseAccountEditor(store: store, item: redis, login: .init(mode: .password, username: "")), dark: dark)
            try write("Memcached-Account", DatabaseAccountEditor(store: store, item: mem, login: .init(mode: .account, username: "admin")), dark: dark)
            try write("MongoDB-Account", DatabaseAccountEditor(store: store, item: mongo, login: .init(mode: .account, username: "admin")), dark: dark)
            try write("HTTP-Editor", Editor(store: store, draft: web), dark: dark)
            try write("Memcached", Editor(store: fresh, draft: mem), dark: dark)
            fresh.page = .php
            try write("PHP-Editor", ContentView(store: fresh).frame(width: 930, height: 590), dark: dark)
            try write("Add-PHP", VersionMenu(store: fresh, engine: .php, selected: "", snapshot: data, installOnly: true) { _ in }, dark: dark)
            try write("PHP-Source", sourceMenu, dark: dark)
            try write("Versions", VersionMenu(store: fresh, engine: .php, selected: "php@8.4", snapshot: data) { _ in }, dark: dark)
            fresh.page = .http
            store.page = .http
            AppLanguage.english.apply()
            try write("PHP-Source-English", sourceMenu, dark: dark)
            try write("Dependencies-Protected-English", DependencySheet(report: protected, install: {}, recheck: {}), dark: dark)
            try write("Settings-English", SettingsView(store: customized), dark: dark)
            try write("Database-Account-English", DatabaseAccountEditor(store: store, item: db, login: .initial(.mysql)), dark: dark)
            try write("HTTP-English", ContentView(store: store).frame(width: 840, height: 590), dark: dark)
            try write("Site-Editor-English", SiteEditor(store: store, target: .init(service: web, site: web.sites[0])), dark: dark)
            try write("HTTP-Editor-English", Editor(store: store, draft: web), dark: dark)
        }
    }
}
#endif
