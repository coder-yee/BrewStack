import SwiftUI
import BrewCore

private struct FolderField: View {
    let title: String
    @Binding var value: String
    var body: some View {
        FieldRow(title) {
            HStack(spacing: 8) {
                ValueField(label: title, value: $value, placeholder: tr("选择目录", "Choose a folder")).help(value)
                MiniButton(icon: "folder", hint: tr("选择\(title)", "Choose \(title)")) {
                    let panel = NSOpenPanel()
                    panel.title = tr("选择\(title)", "Choose \(title)")
                    panel.prompt = tr("选择", "Choose")
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = true
                    panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK, let url = panel.url { value = url.path }
                }
            }
        }
    }
}

struct Editor: View {
    @ObservedObject var store: Store
    @State var draft: Instance
    @State private var selection = 0
    @State private var errorText = ""
    @State private var install = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var pendingPHP: (site: UUID, formula: String)?
    @State private var showInstallLog = false
    @State private var installFailed = false
    private var exists: Bool { store.workspace.instances.contains { $0.id == draft.id } }
    private var title: String {
        let subject = draft.engine.isDatabase ? tr("数据库", "Database") : tr("HTTP 服务", "HTTP Service")
        return exists ? tr("编辑\(subject)", "Edit \(subject)") : tr("添加\(subject)", "Add \(subject)")
    }
    private var canInstall: Bool {
        store.brew != nil && !draft.formula.isEmpty && store.paths[draft.formula] == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Mark(engine: draft.engine)
                Text(title).font(.uiTitle)
                Spacer()
            }.padding(.horizontal, 24).frame(height: draft.engine == .nginx ? 56 : 66)
            Rule()
            VStack(alignment: .leading, spacing: draft.engine == .nginx ? 10 : 14) {
                if draft.engine.isDatabase && !exists {
                    FieldRow(tr("类型", "Type")) {
                        let engines = Engine.allCases.filter(\.isDatabase)
                        ChoiceField(label: tr("数据库类型", "Database type"), choices: engines.map(\.title),
                                    index: engines.firstIndex(of: draft.engine)) { i in
                            if draft.engine != engines[i] {
                                draft = store.make(engines[i])
                                errorText = ""
                            }
                        }
                    }
                }
                FieldRow(tr("名称", "Name")) { ValueField(label: tr("名称", "Name"), value: $draft.name) }
                FieldRow(draft.engine == .nginx ? tr("Nginx 版本", "Nginx Version") : tr("版本", "Version")) {
                    VersionPicker(store: store, engine: draft.engine, formula: $draft.formula).id(draft.engine)
                }
                FieldRow(tr("端口", "Port")) {
                    if draft.engine == .nginx {
                        HStack(spacing: 8) {
                            ValueField(label: "HTTP", value: number($draft.port), prefix: "HTTP")
                            ValueField(label: "HTTPS", value: number($draft.tlsPort), prefix: "HTTPS")
                        }
                    } else {
                        ValueField(label: tr("端口", "Port"), value: number($draft.port), prefix: "127.0.0.1")
                    }
                }
                if draft.engine.usesDataDirectory { FolderField(title: tr("数据目录", "Data Folder"), value: $draft.directory) }
                if draft.engine == .memcached {
                    FieldRow(tr("缓存容量", "Cache Size")) { ValueField(label: tr("缓存容量", "Cache Size"), value: number($draft.cacheMB), suffix: "MB") }
                }
                if draft.engine.isDatabase {
                    Text(draft.engine == .memcached
                         ? tr("停止后清空缓存", "Stopping Memcached clears its cache.")
                         : exists ? tr("更换目录不会迁移数据", "Changing folders leaves existing data in place.")
                         : tr("初始免密，可在「账户与密码」中设置", "Set credentials under Account and Password after saving."))
                        .font(.uiSmall).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 92)
                }
                if draft.engine == .nginx { siteFields.disabled(pendingPHP != nil) }
                if !errorText.isEmpty {
                    Text(errorText).foregroundStyle(Color.warning).font(.uiSmall).lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true).help(errorText)
                }
            }.padding(.horizontal, 24).padding(.vertical, draft.engine == .nginx ? 14 : 22)
            Rule()
            HStack(spacing: 8) {
                if let busy = store.busy {
                    ProgressView().controlSize(.small)
                    Text(busy).lineLimit(1).font(.uiSmall).foregroundStyle(Color.muted)
                }
                if pendingPHP != nil || installFailed {
                    Button(tr("日志", "Log")) { showInstallLog = true }.buttonStyle(ControlButton())
                }
                Spacer(minLength: 0)
                Button(tr("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(ControlButton())
                Button(canInstall ? tr("仅保存", "Save Only") : tr("保存", "Save")) { commit(install: false) }
                    .keyboardShortcut(.defaultAction).buttonStyle(ControlButton(primary: !canInstall))
                    .disabled(store.busy != nil || draft.formula.isEmpty)
                if canInstall {
                    Button(tr("保存并安装", "Save and Install")) {
                        do { _ = try checked(); install = true }
                        catch { errorText = error.localizedDescription }
                    }.buttonStyle(ControlButton(primary: true)).disabled(store.busy != nil)
                }
            }.padding(.horizontal, 24).frame(height: 62).background(Color.panel)
        }
        .frame(width: draft.engine == .nginx ? 576 : 500).fixedSize(horizontal: false, vertical: true)
        .font(.uiBody).foregroundStyle(Color.ink).background(Color.page)
        .onAppear {
            if draft.engine == .nginx && !exists && draft.sites.isEmpty { addSite() }
        }
        .sheet(isPresented: $showInstallLog) { LogView(url: store.installLog) }
        .onChange(of: store.busy) { busy in
            guard busy == nil, let pending = pendingPHP else { return }
            pendingPHP = nil
            if let error = store.problem {
                errorText = error
                installFailed = true
                store.problem = nil
            } else if let version = store.installedSelection(for: pending.formula),
                      let index = draft.sites.firstIndex(where: { $0.id == pending.site }) {
                draft.sites[index].php = version.formula
                errorText = ""
            }
        }
        .onChange(of: locale) { _ in errorText = "" }
        .alert(Request.install(draft.formula).title, isPresented: $install) {
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("安装", "Install")) { commit(install: true) }.disabled(!canInstall)
        } message: { Text(Request.install(draft.formula).detail) }
    }

    private func number(_ value: Binding<Int>) -> Binding<String> {
        Binding(get: { value.wrappedValue == 0 ? "" : String(value.wrappedValue) },
                set: { value.wrappedValue = Int($0) ?? 0 })
    }

    private func addSite() {
        draft.sites.append(Site(host: "", root: "", php: ""))
        selection = draft.sites.count - 1
    }

    @ViewBuilder private var siteFields: some View {
        Rule().padding(.top, 4)
        FieldRow(tr("站点", "Site")) {
            HStack(spacing: 8) {
                if draft.sites.indices.contains(selection) {
                    ChoiceField(label: tr("切换站点", "Switch Site"), choices: draft.sites.map { $0.host.isEmpty ? tr("新站点", "New Site") : $0.host },
                                index: selection, detail: "\(selection + 1) / \(draft.sites.count)") { selection = $0 }
                    MiniButton(icon: "minus", hint: tr("移除站点", "Remove Site")) {
                        let old = selection
                        selection = max(0, old - 1)
                        draft.sites.remove(at: old)
                    }
                } else { Spacer() }
                MiniButton(icon: "plus", hint: tr("添加站点", "Add Site")) { addSite() }
            }
        }
        if draft.sites.indices.contains(selection) {
            SiteFields(store: store, site: $draft.sites[selection]) { name in
                pendingPHP = (draft.sites[selection].id, name)
                installFailed = false
                errorText = ""
            }.id(draft.sites[selection].id)
        }
    }

    private func checked() throws -> Workspace {
        guard !draft.formula.isEmpty else { throw Problem(tr("请选择版本。", "Choose a version.")) }
        var edited = draft
        edited.name = edited.name.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.directory = (edited.directory as NSString).expandingTildeInPath
        for index in edited.sites.indices {
            edited.sites[index].host = edited.sites[index].host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            edited.sites[index].root = (edited.sites[index].root as NSString).expandingTildeInPath
        }
        if edited.engine == .nginx {
            guard exists || !edited.sites.isEmpty else { throw Problem(tr("请添加站点。", "Add at least one site.")) }
            if edited.sites.contains(where: { $0.php == "pending" }) { throw Problem(tr("请先安装并选择 PHP 版本。", "Install and select a PHP version first.")) }
            try Web.validate(edited.sites)
        }
        let result = store.workspace.replacing(edited)
        try result.validate()
        return result
    }
    private func commit(install: Bool) {
        do {
            try store.save(checked())
            dismiss()
            if install { store.perform(.install(draft.formula)) }
        } catch { errorText = error.localizedDescription }
    }
}

struct SiteFields: View {
    @ObservedObject var store: Store
    @Binding var site: Site
    let willInstall: (String) -> Void
    @State private var previousPHP = ""
    @FocusState private var editingRules: Bool
    private var phpOnly: Bool {
        guard mode == 0, !site.root.isEmpty, site.rewriteRules.isEmpty,
              let names = try? SiteRules(site).indexes else { return false }
        let folder = URL(fileURLWithPath: (site.root as NSString).expandingTildeInPath)
        let fm = FileManager.default
        return fm.fileExists(atPath: folder.appendingPathComponent("index.php").path)
            && !names.contains { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }
    private var suggestedPHP: String {
        php.first { $0.formula == previousPHP }?.formula ?? php.first?.formula ?? "pending"
    }
    private var php: [PHPVersion] { store.installedPHP }
    private var mode: Int { site.proxyPort != nil ? 2 : (!site.php.isEmpty ? 1 : 0) }
    var body: some View {
        FieldRow(tr("域名", "Domain")) { ValueField(label: tr("域名", "Domain"), value: $site.host, placeholder: "shop.test") }
        FieldRow(tr("类型", "Type")) {
            HStack(spacing: 0) {
                let modes = [tr("静态", "Static"), "PHP", tr("反向代理", "Reverse Proxy")]
                ForEach(modes.indices, id: \.self) { index in
                    if index != 0 { Rectangle().fill(Color.outline).frame(width: 1) }
                    Button {
                        guard index != mode else { return }
                        if mode == 1 { previousPHP = site.php }
                        site.php = index == 1 ? suggestedPHP : ""
                        site.proxyPort = index == 2 ? 3000 : nil
                    } label: {
                        Text(modes[index])
                            .font(.uiBody.weight(index == mode ? .medium : .regular))
                            .foregroundStyle(index == mode ? Color.brew : Color.muted)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(index == mode ? Color.selection : Color.input)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(index == mode ? .isSelected : [])
                }
            }.frame(height: 32).clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.outline))
        }
        if mode == 2 {
            FieldRow(tr("目标端口", "Target Port")) {
                ValueField(label: tr("目标端口", "Target Port"), value: Binding(get: { site.proxyPort.map(String.init) ?? "" },
                                                             set: { site.proxyPort = Int($0) ?? 0 }), prefix: "127.0.0.1")
            }
        } else {
            FolderField(title: tr("站点目录", "Site Folder"), value: $site.root)
        }
        if mode == 1 {
            FieldRow(tr("PHP 版本", "PHP Version")) {
                let options = php
                let current = store.phpVersion(site.php)
                HStack(spacing: 8) {
                    if options.isEmpty {
                        Text(tr("尚未安装", "Not installed")).foregroundStyle(Color.muted)
                        Spacer()
                    } else {
                        ChoiceField(label: tr("站点 PHP 版本", "Site PHP version"),
                                    choices: options.map { option in
                            options.filter { $0.version == option.version }.count > 1
                                ? option.version + " · " + option.formula : option.version
                        }, index: options.firstIndex { $0.id == current?.id },
                        detail: current == nil && site.php != "pending" ? tr("未安装", "Not installed") : "") { i in
                            site.php = options[i].formula
                        }
                    }
                    PHPInstallButton(store: store, willInstall: willInstall)
                }
            }
        }
        if mode != 2 {
            FieldRow(tr("默认首页", "Index Files")) {
                ValueField(label: tr("默认首页", "Index Files"), value: $site.indexFiles,
                           placeholder: SiteRules.defaultIndex(php: mode == 1))
                    .help(tr("按顺序查找，用空格分隔", "Checked in order, separated by spaces"))
            }
            if phpOnly {
                HStack(spacing: 8) {
                    Text(tr("目录中只有 PHP 首页", "Only a PHP index was found")).foregroundStyle(Color.warning)
                    Button(tr("切换为 PHP", "Use PHP")) { site.php = suggestedPHP }
                        .buttonStyle(.plain).foregroundStyle(Color.brew)
                }.font(.uiSmall).padding(.leading, 92)
            }
            FieldRow(tr("伪静态规则", "Rewrites")) {
                ZStack(alignment: .topLeading) {
                    if site.rewriteRules.isEmpty {
                        Text(SiteRules.fallback(for: site))
                            .foregroundStyle(Color.muted).padding(.leading, 5).allowsHitTesting(false)
                    }
                    TextEditor(text: $site.rewriteRules)
                        .scrollContentBackground(.hidden).focused($editingRules)
                        .autocorrectionDisabled().accessibilityLabel(tr("伪静态规则", "Rewrite rules"))
                }
                .font(.uiSmall.monospaced()).padding(.horizontal, 5).padding(.vertical, 8)
                .frame(height: 76).background(Color.input, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(editingRules ? Color.brew : Color.outline))
                .help(tr("每行一条 Nginx rewrite 或 try_files 指令", "One Nginx rewrite or try_files directive per line"))
            }
        }
        FieldRow("HTTPS") {
            HStack {
                Toggle("HTTPS", isOn: $site.https).labelsHidden().toggleStyle(.switch).controlSize(.small)
                Spacer()
            }
        }
    }
}

struct LogView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var text = ""
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(tr("运行日志", "Service Log")).font(.uiTitle)
                Spacer()
                Button(tr("打开目录", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }.buttonStyle(ControlButton())
                Button(tr("完成", "Done")) { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(ControlButton(primary: true))
            }.padding(20)
            Rule()
            ScrollView {
                Text(text.isEmpty ? tr("暂无日志", "No log entries yet") : text)
                    .font(.uiSmall.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            }.background(Color.input)
        }.frame(width: 660, height: 440).background(Color.page).foregroundStyle(Color.ink)
            .task(id: locale) {
                while !Task.isCancelled {
                    text = Log.tail(url)
                    try? await Task.sleep(nanoseconds: 900_000_000)
                }
            }
    }
}
