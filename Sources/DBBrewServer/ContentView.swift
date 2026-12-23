import SwiftUI
import BrewCore

struct ContentView: View {
    @ObservedObject var store: Store
    @State private var remove: Instance?
    @State private var operation: Request?
    @State private var editor: Instance?
    @State private var siteEditor: SiteEditor.Target?
    @State private var configuration: Instance?
    private struct AccountSelection: Identifiable {
        let item: Instance
        let login: DatabaseLogin
        var id: UUID { item.id }
    }
    @State private var account: AccountSelection?
    @State private var logURL: URL?
    @State private var reviewing: DependencyReport?

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(Color.rule).frame(width: 1)
            VStack(spacing: 0) {
                header
                if store.page == .php {
                    PHPManager(store: store)
                } else if store.rows.isEmpty {
                    catalog
                } else {
                    serviceList
                }
                if let message = store.busy {
                    Rule()
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(message).lineLimit(1)
                        Spacer()
                        Button(tr("查看日志", "View Log")) { logURL = store.currentLog }.buttonStyle(ControlButton())
                    }.padding(14)
                } else if store.checkingDependencies {
                    Rule()
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(tr("正在检查服务依赖…", "Checking service dependencies…"))
                            .font(.uiSmall).foregroundStyle(Color.muted)
                        Spacer()
                    }.padding(.horizontal, 24).frame(height: 52)
                } else if let report = store.dependencyReport, store.brew != nil {
                    Rule()
                    DependencyStatus(report: report) { reviewing = report }
                }
            }.background(Color.page)
        }
        .frame(minWidth: 840, minHeight: 520)
        .font(.uiBody).foregroundStyle(Color.ink).tint(.brew)
        .background(InitialWindowFocus())
        .sheet(item: $editor) { item in
            Editor(store: store, draft: item)
        }
        .sheet(item: $siteEditor) { target in
            SiteEditor(store: store, target: target)
        }
        .sheet(item: $configuration) { item in
            if let file = store.databaseProfile(item).config {
                DatabaseConfigurationEditor(store: store, item: item, file: file)
            }
        }
        .sheet(item: $account) { choice in
            DatabaseAccountEditor(store: store, item: choice.item, login: choice.login)
        }
        .sheet(isPresented: Binding(get: { reviewing != nil }, set: { if !$0 { reviewing = nil } })) {
            if let report = reviewing {
                DependencySheet(report: report) {
                    store.installDependencies(report)
                } recheck: {
                    store.requestDependencyCheck(manual: true)
                }
            }
        }
        .sheet(isPresented: Binding(get: { logURL != nil }, set: { if !$0 { logURL = nil } })) {
            if let logURL { LogView(url: logURL) }
        }
        .alert(tr("移除“\(remove?.name ?? "")”？", "Remove “\(remove?.name ?? "")”?"), isPresented: Binding(get: { remove != nil }, set: { if !$0 { remove = nil } }), presenting: remove) { item in
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("移除", "Remove"), role: .destructive) { store.remove(item) }
        } message: { _ in Text(tr("仅移除配置，保留文件和 Homebrew 软件包。", "This removes the configuration. Your files and Homebrew packages will stay on this Mac.")) }
        .alert(operation?.title ?? "", isPresented: Binding(get: { operation != nil }, set: { if !$0 { operation = nil } }), presenting: operation) { choice in
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(choice.action) { store.perform(choice) }.disabled(store.brew == nil)
        } message: { choice in Text(choice.detail) }
        .alert(PortState.promptTitle, isPresented: $store.showPortPrompt) {
            Button(tr("稍后", "Later"), role: .cancel) { store.deferPortAccess() }
            Button(tr("授权", "Allow")) { store.confirmPortAccess() }
        } message: { Text(PortState.promptDetail) }
        .alert("DB Brew Server", isPresented: Binding(get: { store.problem != nil }, set: { if !$0 { store.problem = nil } })) {
            Button(tr("好", "OK"), role: .cancel) {}
        } message: { Text(store.problem ?? "") }
    }

    var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                BrewMark()
                Text("DB Brew").font(.uiTitle)
            }.padding(.leading, 20).padding(.top, 44).padding(.bottom, 24)
            ForEach(SectionID.allCases) { page in
                let selected = page == store.page
                let count = page == .php ? store.installedPHP.count : store.workspace.services.filter { page.matches($0.engine) }.count
                let title = count > 0 ? "\(page.title), \(count)" : page.title
                SelectionButton(title: title, selected: selected) { store.page = page } label: {
                    HStack(spacing: 10) {
                        Image(systemName: page.glyph).resizable().scaledToFit()
                            .frame(width: 16, height: 16).accessibilityHidden(true)
                        Text(page.title).font(.uiBody.weight(selected ? .semibold : .medium))
                            .lineLimit(1).minimumScaleFactor(0.9)
                        Spacer(minLength: 0)
                        if count > 0 {
                            Text(String(count)).font(.uiSmall.monospacedDigit())
                        }
                    }
                    .padding(.horizontal, 22).frame(height: 40)
                    .foregroundStyle(selected ? Color.brew : Color.muted)
                    .background(selected ? Color.selection : Color.clear)
                    .overlay(alignment: .leading) {
                        if selected { Rectangle().fill(Color.brew).frame(width: 3) }
                    }.contentShape(Rectangle())
                }
            }
            Spacer()
            Rule()
            HStack(spacing: 8) {
                Circle().fill(store.brew == nil ? Color.orange : Color.good).frame(width: 7, height: 7)
                if let brew = store.brew {
                    Text("Homebrew").font(.uiSmall.weight(.medium)).foregroundStyle(Color.muted)
                        .help(brew.executable.path)
                } else {
                    Link(tr("安装 Homebrew", "Get Homebrew"),
                         destination: URL(string: tr("https://brew.sh/zh-cn/", "https://brew.sh/"))!)
                        .font(.uiSmall)
                }
                Spacer(minLength: 0)
                MiniButton(icon: "arrow.clockwise", hint: tr("刷新 Homebrew 并检查依赖", "Refresh Homebrew and Check Dependencies")) {
                    store.refresh()
                    store.requestDependencyCheck(manual: true)
                }.disabled(store.busy != nil)
            }.padding(.horizontal, 16).frame(height: 54)
        }
        .frame(width: 188).background(Color.rail)
    }

    var header: some View {
        HStack(spacing: 10) {
            Text(store.page.title).font(.uiTitle)
            if store.page == .http && !store.rows.isEmpty {
                let count = store.rows.reduce(0) { $0 + $1.sites.count }
                Text(tr("\(count) 个站点", count == 1 ? "1 site" : "\(count) sites")).font(.uiSmall).foregroundStyle(Color.muted)
            } else if !store.rows.isEmpty {
                let running = store.rows.filter { store.active.contains($0.id) }.count
                Text(tr("\(running) 个运行中", "\(running) running")).font(.uiSmall).foregroundStyle(Color.muted)
            }
            Spacer()
            if store.page == .http {
                Menu {
                    Button(tr("同步 hosts", "Sync Hosts File")) { store.syncHostsFromMenu() }
                    if store.paths["mkcert"] == nil {
                        Button(tr("安装 mkcert…", "Install mkcert…")) { operation = .install("mkcert") }
                            .disabled(store.brew == nil)
                    }
                } label: { ActionIcon(symbol: "slider.horizontal.3") }
                    .actionMenu()
                    .accessibilityLabel(tr("域名与证书", "Domains and Certificates")).help(tr("域名与证书", "Domains and Certificates"))
            }
            if store.page == .php {
                PHPInstallButton(store: store, primary: true)
            } else {
                AddButton(title: store.page.action, primary: true) {
                    editor = store.make(store.page.engine)
                }
            }
        }.disabled(store.busy != nil).padding(.horizontal, 28).padding(.top, 40).padding(.bottom, 20)
    }

    var catalog: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(tr("服务", "Service")).frame(maxWidth: .infinity, alignment: .leading)
                Text(tr("默认端口", "Default Port")).frame(width: 100, alignment: .leading)
                Text(tr("本机版本", "Installed Versions")).frame(width: 130, alignment: .leading)
                Text(tr("操作", "Actions")).frame(width: 64, alignment: .center)
            }.font(.uiSmall).foregroundStyle(Color.muted).frame(height: 34)
            Rule()
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Engine.allCases.filter(store.page.matches), id: \.self) { engine in
                        let versions = store.formulas(for: engine).compactMap { store.paths[$0]?.lastPathComponent }
                        HStack(spacing: 12) {
                            HStack(spacing: 12) {
                                Mark(engine: engine)
                                Text(engine.title).font(.uiBody.weight(.semibold))
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Text(String(engine.defaultPort)).monospacedDigit().frame(width: 100, alignment: .leading)
                            Text(versions.isEmpty ? tr("未安装", "Not installed") : versions.joined(separator: tr("、", ", ")))
                                .lineLimit(1).foregroundStyle(Color.muted).frame(width: 130, alignment: .leading)
                            AddButton(title: tr("添加", "Add"), accessibilityTitle: tr("添加 \(engine.title)", "Add \(engine.title)")) {
                                editor = store.make(engine)
                            }.frame(width: 64).disabled(store.busy != nil)
                        }.frame(height: 60).contentShape(Rectangle())
                        Rule()
                    }
                }
            }
        }.padding(.horizontal, 28)
    }

    private var serviceList: some View {
        let web = store.page == .http
        return VStack(spacing: 0) {
            HStack(spacing: ServiceColumns.gap) {
                Text(web ? tr("服务 / 站点域名", "Service / Domain") : tr("名称", "Name"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(web ? tr("版本 / 类型", "Version / Type") : tr("版本", "Version"))
                    .frame(width: ServiceColumns.version, alignment: .leading)
                Text(tr("端口", "Port")).frame(width: ServiceColumns.port, alignment: .leading)
                Text(tr("状态", "Status")).frame(width: ServiceColumns.status, alignment: .leading)
                Text(tr("操作", "Actions")).frame(width: ServiceColumns.actions(web))
            }.font(.uiSmall).foregroundStyle(Color.muted).frame(height: 34)
            Rule()
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(store.rows) { item in
                        row(item)
                        Rule()
                        if web {
                            ForEach(item.sites) { site in
                                siteRow(site, in: item)
                                Rule()
                            }
                        }
                    }
                }
            }
        }.padding(.horizontal, 28)
    }

    private func row(_ item: Instance) -> some View {
        let web = item.engine == .nginx
        let active = store.active.contains(item.id)
        let installed = store.paths[item.formula] != nil
        return HStack(spacing: ServiceColumns.gap) {
            HStack(spacing: 12) {
                Mark(engine: item.engine)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name).font(.uiBody.weight(.semibold)).lineLimit(1)
                    if item.engine.isDatabase && !item.name.hasPrefix(item.engine.title) {
                        Text(item.engine.title).font(.uiSmall).foregroundStyle(Color.muted)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                .onTapGesture(count: 2) { if !active && store.busy == nil { editor = item } }
                .help(item.directory.isEmpty ? item.formula : item.directory)
            Text(store.version(item)).lineLimit(1).help(item.formula)
                .frame(width: ServiceColumns.version, alignment: .leading)
            Text(item.listeningPorts.map(String.init).joined(separator: " / "))
                .lineLimit(1).frame(width: ServiceColumns.port, alignment: .leading)
            Status(running: active, installed: installed).frame(width: ServiceColumns.status, alignment: .leading)
            serviceActions(item)
        }.font(.uiBody.monospacedDigit()).frame(height: ServiceColumns.height)
            .background(web ? Color.panel : Color.clear)
    }

    private func serviceActions(_ item: Instance) -> some View {
        let active = store.active.contains(item.id)
        let installed = store.paths[item.formula] != nil
        let missing = store.missing(for: item)
        return HStack(spacing: 8) {
            RunButton(running: active, needsInstall: missing != nil) {
                if active { store.stop(item) }
                else if let missing { operation = .install(missing) }
                else { store.start(item) }
            }.disabled(!active && store.brew == nil)
            if item.engine == .nginx {
                MiniButton(icon: "plus", hint: tr("添加站点", "Add Site")) {
                    siteEditor = .init(service: item)
                }
            }
            MoreActions(title: tr("\(item.name) 的更多操作", "More actions for \(item.name)")) {
                if item.engine == .nginx {
                    Button(tr("添加站点…", "Add Site…")) { siteEditor = .init(service: item) }
                }
                Button(item.engine == .nginx ? tr("编辑服务与站点…", "Edit Service and Sites…") : tr("编辑…", "Edit…")) { editor = item }.disabled(active)
                if active { Button(tr("重新启动", "Restart")) { store.restart(item) }.disabled(store.brew == nil) }
                Button(installed ? tr("查看日志", "View Log") : tr("查看安装日志", "View Installation Log")) {
                    logURL = installed ? store.log(item) : store.installLog
                }
                if item.engine.isDatabase {
                    Divider()
                    if item.engine.databaseKind != nil {
                        Button(tr("编辑配置…", "Edit Configuration…")) { configuration = item }
                    }
                    Button(tr("账户与密码…", "Account and Password…")) {
                        do { account = AccountSelection(item: item, login: try store.databaseProfile(item).login()) }
                        catch { store.problem = error.localizedDescription }
                    }.disabled(!installed)
                }
                if item.engine != .memcached {
                    Button(tr("打开配置目录", "Open Configuration Folder")) { store.reveal(store.runtime(item)) }
                }
                if item.engine.usesDataDirectory {
                    Button(tr("打开数据目录", "Open Data Folder")) { store.reveal(URL(fileURLWithPath: item.directory)) }
                }
                Divider()
                Button(item.engine == .nginx ? tr("移除服务…", "Remove Service…") : tr("移除…", "Remove…"), role: .destructive) { remove = item }.disabled(active)
            }
        }.frame(width: ServiceColumns.actions(item.engine == .nginx)).disabled(store.busy != nil)
    }

    private func siteRow(_ site: Site, in item: Instance) -> some View {
        let version = store.phpVersion(site.php)?.title ?? store.workspace.phpFormula(site.php).map {
            $0.replacingOccurrences(of: "php@", with: "PHP ") + tr(" · 未安装", " · Not installed")
        }
        let details = SiteRowDetails(site: site, service: item, phpVersion: version,
                                     needsTrust: store.active.contains(item.id) && store.untrustedSites.contains(site.id))
        let running = store.active.contains(item.id)
        let missing = store.missingToStart(site, in: item)
        return SiteTableRow(details: details, serviceRunning: running, busy: store.busy != nil,
                            needsInstall: missing != nil, canStart: store.brew != nil) {
            if let missing { operation = .install(missing) }
            else { store.toggleSite(site.id, in: item.id) }
        } changeStartup: {
            store.setSiteEnabled(!site.isEnabled, siteID: site.id, in: item.id)
        } visit: {
            if details.needsTrust { operation = .trust(service: item.id, site: site.id, host: site.host) }
            else if let url = URL(string: details.address) { NSWorkspace.shared.open(url) }
        } reveal: {
            let path = (site.root as NSString).expandingTildeInPath
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else {
                store.problem = tr("找不到站点目录。", "Site folder not found.")
                return
            }
            store.reveal(URL(fileURLWithPath: path, isDirectory: true))
        } edit: {
            siteEditor = .init(service: item, site: site)
        } remove: {
            Task {
                do { try await store.removeSite(site, in: item.id) }
                catch { store.problem = error.localizedDescription }
            }
        }
    }
}

struct MoreActions<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        Menu(content: content) { ActionIcon(symbol: "ellipsis") }
            .actionMenu()
            .accessibilityLabel(title)
    }
}

private struct ActionIcon: View {
    let symbol: String
    var body: some View {
        Image(systemName: symbol).font(.uiBody.weight(.medium)).foregroundStyle(Color.ink)
    }
}

private extension View {
    func actionMenu() -> some View {
        menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .frame(width: 30, height: 30)
            .background(Color.panel, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.outline).allowsHitTesting(false))
    }
}
