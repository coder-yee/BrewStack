import SwiftUI
import BrewCore

struct VersionPicker: View {
    @ObservedObject var store: Store
    let engine: Engine
    @Binding var formula: String
    @State private var open = false

    var body: some View {
        let local = store.paths[formula]?.lastPathComponent.components(separatedBy: "_").first
        let remote = store.catalogs[engine]?.available.first(where: { $0.formula == formula })?.version
        let info = local.map { $0 + " · " + tr("已安装", "Installed") } ?? remote ?? ""
        return Button { open = true } label: {
            ChoiceLabel(title: formula.isEmpty ? tr("选择版本", "Choose a version") : formula, detail: info)
        }.buttonStyle(.plain)
            .accessibilityLabel(tr("选择 \(engine.title) 版本", "Choose a \(engine.title) version"))
            .accessibilityValue(formula)
            .popover(isPresented: $open, arrowEdge: .bottom) {
                VersionMenu(store: store, engine: engine, selected: formula) { entry in
                    formula = entry
                    open = false
                }
            }
    }
}

struct VersionMenu: View {
    @ObservedObject var store: Store
    let engine: Engine
    let selected: String
    var snapshot: VersionCatalog? = nil
    var installOnly = false
    @State var query = ""
    let choose: (String) -> Void
    @State private var catalog = VersionCatalog()
    @State private var loading = true
    @State private var brewError = false
    @State private var historyError = false
    @State private var revision = 0
    @FocusState private var focused: Bool

    private var rows: [VersionEntry] {
        let source = snapshot ?? catalog
        if installOnly { return PHPVersion.installEntries(source, paths: store.paths, query: query) }
        return source.entries(for: engine, installed: store.paths, selected: selected, query: query)
    }

    private func select(_ name: String) {
        if !installOnly || store.paths[name] == nil { choose(name) }
    }

    private func installed(_ archive: PHPSourceArchive) -> Bool {
        store.paths[archive.formula] != nil || store.installedPHP.contains { $0.version == archive.version }
    }

    private func selectSource(_ archive: PHPSourceArchive) {
        guard !installed(archive) else { return }
        choose(archive.urlString)
    }

    @ViewBuilder private func sourceResult(_ archive: PHPSourceArchive?) -> some View {
        if let archive {
            HStack(spacing: 12) {
                Mark(engine: .php)
                VStack(alignment: .leading, spacing: 4) {
                    Text("PHP " + archive.version).fontWeight(.semibold).monospacedDigit()
                    Text(tr("php.net · 官方源码包", "php.net · Official source archive"))
                        .font(.uiSmall).foregroundStyle(Color.muted)
                }
                Spacer()
                if installed(archive) {
                    Text(tr("已安装", "Installed")).foregroundStyle(Color.good)
                } else {
                    Button(tr("安装…", "Install…")) { selectSource(archive) }
                        .buttonStyle(ControlButton(primary: true))
                }
            }.padding(.horizontal, 14).help(archive.urlString)
        } else {
            Text(tr("不支持此链接。请粘贴 php.net 官方源码包直链。", "Unsupported URL. Paste a PHP source archive link from php.net."))
                .foregroundStyle(Color.warning).padding(.horizontal, 14)
        }
    }

    private var note: String? {
        if brewError {
            return store.brew == nil
                ? tr("未找到 Homebrew，可手动输入公式。", "Homebrew was not found. Enter a formula manually.")
                : tr("Brew 查询失败，可刷新或手动输入公式", "Homebrew search failed. Refresh or enter a formula manually.")
        }
        return historyError ? tr("历史版本暂不可用", "Older versions are temporarily unavailable.") : nil
    }

    var body: some View {
        let acceptsSource = installOnly && engine == .php
        let isLink = acceptsSource && query.contains("://")
        let archive = isLink ? PHPSourceArchive(urlString: query.trimmingCharacters(in: .whitespacesAndNewlines)) : nil
        let options = isLink ? [] : rows
        let searching = loading && snapshot == nil
        let search = acceptsSource
            ? tr("搜索版本或粘贴 php.net 源码链接", "Search versions or paste a php.net source URL")
            : tr("搜索版本或公式", "Search versions or formulas")
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Color.muted)
                TextField(search, text: $query, prompt: Text(search).foregroundColor(.muted))
                    .textFieldStyle(.plain).focused($focused).autocorrectionDisabled()
                    .onSubmit {
                        if isLink {
                            if let archive { selectSource(archive) }
                        } else if let exact = options.first(where: { $0.formula == query || $0.version == query }) {
                            select(exact.formula)
                        } else if let manual = VersionCatalog.custom(query, engine: engine) {
                            select(manual)
                        } else if options.count == 1 { select(options[0].formula) }
                    }
                if isLink {
                    MiniButton(icon: "xmark", hint: tr("清除搜索", "Clear Search")) {
                        query = ""
                        focused = true
                    }
                } else if searching { ProgressView().controlSize(.small) }
                else { MiniButton(icon: "arrow.clockwise", hint: tr("重新搜索", "Search Again")) { revision += 1 } }
            }.frame(height: 42).padding(.horizontal, 14)
            Rule()
            if isLink {
                sourceResult(archive).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else {
                versionList(options, searching: searching)
            }
        }.frame(width: acceptsSource ? 428 : 356, height: isLink ? 116 : 302)
            .font(.uiBody).foregroundStyle(Color.ink).background(Color.page)
            .onAppear { focused = true }
            .onChange(of: store.preferences) { _ in revision += 1 }
            .task(id: revision) { await load() }
    }

    private func versionList(_ options: [VersionEntry], searching: Bool) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(options, id: \.formula) { row in
                        let installed = store.paths[row.formula] != nil
                        let exactLabel = installOnly ? tr("指定版本", "Exact") : tr("历史版本", "Older")
                        let status = installed ? tr("已安装", "Installed") : row.isHistorical ? exactLabel : ""
                        VersionRow(entry: row, installed: installed, status: status,
                                   selected: selected == row.formula) { select(row.formula) }
                            .disabled(installOnly && installed)
                    }
                    if let manual = VersionCatalog.custom(query, engine: engine),
                       !options.contains(where: { $0.formula == manual }), !installOnly || store.paths[manual] == nil {
                        Button { select(manual) } label: {
                            HStack {
                                Image(systemName: "plus.circle")
                                Text(tr("手动指定 \(manual)", "Use \(manual)")).lineLimit(1).truncationMode(.middle)
                                Spacer()
                            }.padding(9).contentShape(Rectangle()).foregroundStyle(Color.brew)
                        }.buttonStyle(.plain)
                    } else if options.isEmpty {
                        Text(searching ? tr("正在搜索…", "Searching…") : tr("没有匹配的版本", "No matching versions"))
                            .foregroundStyle(Color.muted).padding(.vertical, 36)
                    }
                }.padding(.vertical, 4)
            }.frame(maxHeight: .infinity)
            if let note {
                Rule()
                Text(note).font(.uiSmall).foregroundStyle(Color.muted).frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
        }
    }

    @MainActor private func load() async {
        if snapshot != nil { return }
        loading = true
        brewError = false
        historyError = false
        catalog = store.catalogs[engine] ?? VersionCatalog()
        store.refresh()
        guard let brew = store.brew else {
            brewError = true
            loading = false
            return
        }
        async let main: Void = loadBrew(brew)
        async let extra: Void = loadExtra(brew.network)
        _ = await (main, extra)
        if !Task.isCancelled { loading = false }
    }

    @MainActor private func loadBrew(_ brew: Brew) async {
        do {
            let names = try await brew.search(engine)
            try Task.checkCancellation()
            if catalog.available.isEmpty { catalog.available = names }
            store.catalogs[engine] = catalog
            let results = try await brew.details(names, for: engine)
            try Task.checkCancellation()
            catalog.available = results
            store.catalogs[engine] = catalog
        } catch {
            guard !Task.isCancelled else { return }
            if engine != .mongodb || catalog.extra.isEmpty {
                brewError = true
            }
        }
    }

    @MainActor private func loadExtra(_ network: BrewNetwork) async {
        // MongoDB is not in core. Its official tap is browsable before installation.
        guard engine != .postgresql else { return }
        do {
            let result = try await RemoteVersions.fetch(for: engine, network: network)
            try Task.checkCancellation()
            catalog.extra = result
            store.catalogs[engine] = catalog
            if engine == .mongodb && !result.isEmpty { brewError = false }
        } catch {
            if !Task.isCancelled && engine != .mongodb { historyError = true }
        }
    }
}

private struct VersionRow: View {
    let entry: VersionEntry
    let installed: Bool
    let status: String
    let selected: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.uiSmall.bold())
                    .foregroundStyle(Color.brew).opacity(selected ? 1 : 0)
                if let version = entry.version {
                    Text(version).monospacedDigit().fontWeight(.medium).frame(minWidth: 62, alignment: .leading)
                }
                Text(entry.formula).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(entry.version == nil ? Color.ink : Color.muted)
                Spacer(minLength: 4)
                if !status.isEmpty {
                    Text(status).font(.uiSmall).foregroundStyle(installed ? Color.good : Color.muted).fixedSize()
                }
            }
            .padding(.horizontal, 14).frame(height: 34)
            .background(hover ? Color.faint : selected ? Color.selection : Color.clear)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hover = $0 }
    }
}
