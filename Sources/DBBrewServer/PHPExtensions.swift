import SwiftUI
import BrewCore

// Completing an install locks only this selection. Refreshing dependencies
// must not unlock it, while explicitly choosing even the same version must.
struct PECLInstallSelection {
    private(set) var release: PECLRelease?
    private(set) var completed = false
    private(set) var revision = 0
    var canInstall: Bool { release != nil && !completed }

    mutating func select(_ choice: PECLRelease?) {
        release = choice
        completed = false
        refresh()
    }

    mutating func didInstall() {
        completed = true
        refresh()
    }

    mutating func refresh() { revision += 1 }
}

struct PHPExtensions: View {
    @ObservedObject var store: Store
    let php: PHPVersion
    #if DEBUG
    var sample = false
    #endif
    @Environment(\.dismiss) private var dismiss
    @State private var local = false
    @State private var query = ""
    @State private var packages: [String] = []
    @State private var selected: String?
    @State private var releases: [PECLRelease] = []
    @State private var installSelection = PECLInstallSelection()
    @State private var installing = false
    private var selection: PECLRelease? { installSelection.release }
    @State private var loaded: [String: String] = [:]
    @State private var runtimeVersion: String?
    @State private var managed: [PECLConfiguration.Entry] = []
    @State private var plan: PECLPlan?
    private struct Request: Equatable {
        let release: PECLRelease?
        let flags: [String]
        let revision: Int
    }
    private var request: Request { Request(release: selection, flags: flags, revision: installSelection.revision) }
    private var ready: Bool { plan != nil && plan?.release == selection && plan?.options == flags }
    @State private var loading = false
    @State private var reading = false
    @State private var checking = false
    @State private var confirmed = false
    @State private var bundledSelection: [String] = []
    @State private var confirmBundled = false
    private var missingBundled: [String] {
        PHPBundledSource.missing(version: runtimeVersion ?? "", loaded: loaded, managed: managed)
    }
    @State private var showLog = false
    @State private var options = ""
    @State private var advanced = false
    @State private var failure: String?
    @State private var notice: String?
    @State private var revision = 0
    private var profile: PHPProfile { store.profile(for: php) }
    private var catalog: PECLCatalog { PECLCatalog(network: store.brew?.network ?? BrewNetwork()) }
    private var pending: Bool { installing || store.busy != nil }
    private var canInstall: Bool { installSelection.canInstall && ready && !pending && !reading && !checking }
    private var flags: [String] { options.split(whereSeparator: \.isWhitespace).map(String.init) }
    private var matches: [String] { packages.filter(matchesQuery) }
    private func matchesQuery(_ name: String) -> Bool {
        let filter = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return filter.isEmpty || name.localizedCaseInsensitiveContains(filter)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(tr("管理扩展", "Extensions")).font(.uiTitle)
                Text(php.title).foregroundStyle(Color.muted)
                Spacer()
                Picker("", selection: $local) {
                    Text(tr("在线安装", "Browse PECL")).tag(false)
                    Text(tr("已安装", "Installed")).tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 204)
                    .disabled(pending)
            }.padding(18)
            Rule()
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Color.muted)
                TextField(tr("搜索扩展", "Search extensions"), text: $query)
                    .textFieldStyle(.plain).autocorrectionDisabled()
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(Color.muted)
                }
                if !local && !packages.isEmpty {
                    Text("PECL · \(matches.count)").font(.uiSmall).foregroundStyle(Color.muted)
                }
                Button { revision += 1 } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 24, height: 26).contentShape(Rectangle())
                }.buttonStyle(.plain).help(tr("刷新", "Refresh"))
            }.padding(.horizontal, 18).frame(height: 42).disabled(pending)
            Rule()
            Group {
                if local { installedList }
                else {
                    HStack(spacing: 0) {
                        packageList.frame(width: 224)
                        Rectangle().fill(Color.rule).frame(width: 1)
                        detail
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).disabled(pending)
            Rule()
            footer
        }
        .frame(width: 658, height: 460).font(.uiBody).foregroundStyle(Color.ink)
        .background(Color.page).interactiveDismissDisabled(pending)
        .task(id: revision) { await reload() }
        .task(id: selected) { await loadReleases() }
        .task(id: request) { await checkVersion() }
        .onChange(of: local) { _ in query = ""; notice = nil }
        .onChange(of: query) { _ in
            if !local, let selected, !matchesQuery(selected) {
                self.selected = nil
                installSelection.select(nil)
                notice = nil
                failure = nil
            }
        }
        .sheet(isPresented: $showLog) { LogView(url: profile.log) }
        .alert(tr("安装 \(selection?.id ?? "")？", "Install \(selection?.id ?? "")?"), isPresented: $confirmed) {
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("确认安装", "Install")) { install() }
        } message: {
            Text(confirmation)
        }
        .alert(tr("补装 PHP 扩展？", "Build bundled PHP extensions?"), isPresented: $confirmBundled) {
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("确认补装", "Build")) { installBundled() }
        } message: {
            Text(bundledSelection.joined(separator: ", ") + "\n\n" +
                 tr("优先使用已校验的本机源码，缺少时从 php.net 下载。验证通过后更新 \(php.title) 的配置，并重启正在使用的该版本。",
                    "Use verified cached PHP source or download it from php.net. After validation, update \(php.title) and restart it if running."))
        }
    }

    @ViewBuilder private var packageList: some View {
        if loading { ProgressView().controlSize(.small) }
        else if matches.isEmpty { Text(tr("没有匹配的扩展", "No matches")).foregroundStyle(Color.muted) }
        else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(matches, id: \.self) { package in
                        Button {
                            if selected != package {
                                installSelection.select(nil)
                                releases = []
                                selected = package
                                options = ""
                                advanced = false
                                notice = nil
                            } else if installSelection.completed || failure != nil {
                                choose(selection)
                            }
                        } label: {
                            HStack {
                                Text(package).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                if loaded.keys.contains(where: { $0.lowercased() == package.lowercased() }) {
                                    Image(systemName: "checkmark").font(.uiSmall).foregroundStyle(Color.good)
                                }
                            }.padding(.horizontal, 18).frame(height: 32)
                            .background(selected == package ? Color.selection : Color.clear)
                            .foregroundStyle(selected == package ? Color.brew : Color.ink)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.padding(.vertical, 5)
            }.background(Color.rail)
        }
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 13) {
            if let selected {
                HStack {
                    Text(selected).font(.uiTitle).lineLimit(1)
                    Spacer()
                    if let installed = managed.first(where: { $0.id == selected.lowercased() }) {
                        Text(installed.version + (installed.enabled ? tr(" · 已启用", " · Enabled") : tr(" · 已停用", " · Disabled")))
                            .font(.uiSmall).foregroundStyle(Color.muted)
                    }
                }
                if reading { ProgressView().controlSize(.small) }
                else if releases.isEmpty { Text(tr("没有匹配版本", "No compatible releases")).foregroundStyle(Color.muted) }
                else {
                    ChoiceField(label: tr("扩展版本", "Extension version"),
                                choices: releases.map { $0.version + "  ·  " + $0.stability },
                                index: selection.flatMap { releases.firstIndex(of: $0) }) { index in
                        guard releases.indices.contains(index) else { return }
                        choose(releases[index])
                    }
                    DisclosureGroup(tr("编译选项", "Configure options"), isExpanded: $advanced) {
                        ValueField(label: tr("编译选项", "Configure options"), value: $options,
                                   placeholder: tr("默认选项", "Use package defaults")).padding(.top, 4)
                    }.foregroundStyle(Color.muted)
                    if checking {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(tr("正在检查依赖…", "Checking dependencies…"))
                        }.foregroundStyle(Color.muted)
                    } else if let plan, ready {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 7) {
                                let additions = changes(plan)
                                Label(additions.isEmpty ? tr("依赖已满足", "Dependencies satisfied")
                                                        : tr("确认后补齐依赖", "Install prerequisites on confirmation"),
                                      systemImage: additions.isEmpty ? "checkmark.circle" : "arrow.down.circle")
                                    .foregroundStyle(additions.isEmpty ? Color.good : Color.brew)
                                ForEach(additions, id: \.self) { Text($0) }
                                let reused = plan.graph.reused + plan.reusedLibraries
                                if !reused.isEmpty {
                                    Text(tr("复用 ", "Using ") + reused.joined(separator: " · "))
                                        .foregroundStyle(Color.muted)
                                }
                            }.font(.uiSmall).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                Spacer(minLength: 0)
            } else {
                Spacer()
                Label(tr("选择左侧扩展", "Choose an extension"), systemImage: "puzzlepiece.extension")
                    .foregroundStyle(Color.muted).frame(maxWidth: .infinity)
                Spacer()
            }
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var installedList: some View {
        let entries = managed.filter { matchesQuery($0.package) }
        let other = loaded.keys.filter { name in
            matchesQuery(name) && !managed.contains { entry in
                entry.id == name.lowercased() || entry.files.contains { $0.deletingPathExtension().lastPathComponent.lowercased() == name.lowercased() }
            }
        }.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(entries) { item in
                    HStack {
                        Text(item.package).fontWeight(.medium).frame(width: 180, alignment: .leading)
                        Text(item.version).monospacedDigit()
                        Spacer()
                        Text(item.enabled ? tr("已启用", "Enabled") : tr("已停用", "Disabled"))
                            .foregroundStyle(item.enabled ? Color.good : Color.muted).font(.uiSmall)
                        Toggle("", isOn: Binding(get: { item.enabled }, set: { setEnabled($0, for: item) }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.small).accessibilityLabel(item.package)
                    }.frame(height: 42)
                    Rule()
                }
                ForEach(other, id: \.self) { name in
                    HStack {
                        Text(name).frame(width: 180, alignment: .leading)
                        Text(loaded[name] ?? "").foregroundStyle(Color.muted).monospacedDigit()
                        Spacer()
                        Text(tr("已加载", "Loaded")).font(.uiSmall).foregroundStyle(Color.muted)
                    }.frame(height: 38)
                    Rule()
                }
                if other.isEmpty && entries.isEmpty {
                    Text(tr("没有匹配的扩展", "No matches")).foregroundStyle(Color.muted).padding()
                }
            }.padding(.horizontal, 18)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let busy = store.busy {
                ProgressView().controlSize(.small)
                Text(busy).lineLimit(1)
            } else if let failure {
                ScrollView {
                    Text(failure).foregroundStyle(Color.warning).font(.uiSmall)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 40)
            } else if let notice {
                Text(notice).foregroundStyle(Color.good).lineLimit(2)
            }
            Spacer(minLength: 0)
            MiniButton(icon: "doc.plaintext", hint: tr("安装日志", "Install Log")) { showLog = true }
            Button(tr("完成", "Done")) { dismiss() }.buttonStyle(ControlButton())
                .keyboardShortcut(.cancelAction).disabled(pending)
            if local && !missingBundled.isEmpty {
                Menu(tr("补装扩展", "Build bundled")) {
                    Button(tr("全部缺失项", "All missing")) {
                        bundledSelection = missingBundled
                        confirmBundled = true
                    }
                    Divider()
                    ForEach(missingBundled, id: \.self) { name in
                        Button(name) {
                            bundledSelection = [name]
                            confirmBundled = true
                        }
                    }
                }.fixedSize().disabled(pending)
            } else if !local {
                Button(tr("安装", "Install")) { confirmed = true }
                    .buttonStyle(ControlButton(primary: !installSelection.completed))
                    .disabled(!canInstall)
            }
        }.padding(.horizontal, 16).frame(height: 64)
    }

    private func refreshInstalled() async throws {
        let text = try await profile.load()
        managed = PECLConfiguration(text).entries
        let inventory = try await profile.inventory()
        loaded = inventory.modules
        runtimeVersion = inventory.version
    }

    private func reload() async {
        #if DEBUG
        if sample {
            packages = ["amqp", "APCu", "brotli", "event", "grpc", "igbinary", "imagick", "memcached", "mongodb", "redis", "xdebug"]
            selected = "imagick"
            loaded = ["apcu": "5.1.28"]
            releases = ["3.8.0", "3.7.0"].map { PECLRelease(package: "imagick", version: $0, stability: "stable") }
            installSelection.select(releases.first)
            return
        }
        #endif
        loading = true
        selected = nil
        installSelection.select(nil)
        failure = nil
        notice = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            try await refreshInstalled()
            let names = try await catalog.packages()
            try Task.checkCancellation()
            packages = names
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }

    private func loadReleases() async {
        #if DEBUG
        if sample { return }
        #endif
        guard let package = selected else { reading = false; return }
        reading = true
        failure = nil
        defer { if !Task.isCancelled { reading = false } }
        do {
            let versions = try await catalog.releases(for: package, phpVersion: runtimeVersion ?? php.version)
            try Task.checkCancellation()
            releases = versions
            installSelection.select(versions.first(where: { $0.stability == "stable" }) ?? versions.first)
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }

    private func changes(_ plan: PECLPlan) -> [String] {
        var lines: [String] = []
        if !plan.graph.enable.isEmpty {
            lines.append(tr("启用 ", "Enable ") + plan.graph.enable.joined(separator: ", "))
        }
        if !plan.additionalReleases.isEmpty {
            lines.append("PECL · " + plan.additionalReleases.map(\.id).joined(separator: ", "))
        }
        if !plan.brewInstalls.isEmpty {
            lines.append("Homebrew · " + plan.brewInstalls.joined(separator: ", "))
        }
        if plan.buildsImageMagick {
            lines.append(tr("将单独编译 ImageMagick，支持 JPEG、PNG、WebP 和 GIF，保留现有库。需要 HEIC 或 TIFF 时请指定完整版本。",
                            "Build isolated ImageMagick for JPEG, PNG, WebP and GIF. Use a full installation for HEIC or TIFF."))
        }
        return lines
    }

    private var confirmation: String {
        let lines = plan.map(changes) ?? []
        let summary = tr("将编译并加载 pecl.php.net 的第三方源码。验证后更新 \(php.title) 的 php.ini，并重启使用中的该版本。",
                         "Build and load third-party code from pecl.php.net. Update php.ini and restart \(php.title) if in use after validation.")
        return (lines + [summary]).joined(separator: "\n\n")
    }

    private func checkVersion() async {
        #if DEBUG
        if sample {
            if let selection { plan = .sample(selection) }
            return
        }
        #endif
        plan = nil
        guard let choice = selection else { checking = false; return }
        failure = nil
        checking = true
        defer { if !Task.isCancelled { checking = false } }
        do {
            guard let brew = store.brew else { throw Problem(tr("未找到 Homebrew。", "Homebrew not found.")) }
            try await Task.sleep(nanoseconds: 240_000_000)
            let next = try await PECLPlan.resolve(choice, options: flags, profile: profile, brew: brew)
            try Task.checkCancellation()
            plan = next
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }

    private func choose(_ choice: PECLRelease?) {
        plan = nil
        notice = nil
        installSelection.select(choice)
    }

    private func install() {
        guard let choice = selection, let plan, canInstall else { return }
        installing = true
        failure = nil
        notice = nil
        Task {
            defer { installing = false }
            do {
                try await store.installPECL(choice, options: flags, for: php, approved: plan)
                installSelection.didInstall()
                try await refreshInstalled()
                notice = tr("\(choice.id) 已启用", "\(choice.id) enabled")
            } catch { failure = error.localizedDescription }
        }
    }

    private func installBundled() {
        guard let version = runtimeVersion, !pending else { return }
        let names = bundledSelection
        installing = true
        notice = nil
        failure = nil
        Task {
            defer { installing = false }
            do {
                try await store.installBundled(names, version: version, for: php)
                try await refreshInstalled()
                installSelection.refresh()
                notice = tr("已补装并启用 \(names.count) 项扩展", "Built and enabled \(names.count) extensions")
            } catch { failure = error.localizedDescription }
        }
    }

    private func setEnabled(_ enabled: Bool, for entry: PECLConfiguration.Entry) {
        failure = nil
        notice = nil
        Task {
            do {
                try await store.setPECL(entry.package, enabled: enabled, for: php)
                try await refreshInstalled()
                installSelection.refresh()
                notice = enabled ? tr("已启用 \(entry.package)", "Enabled \(entry.package)") : tr("已停用 \(entry.package)", "Disabled \(entry.package)")
            } catch { failure = error.localizedDescription }
        }
    }
}
