import SwiftUI
import BrewCore

struct SettingsView: View {
    @ObservedObject var store: Store
    @State private var draft: AppPreferences
    @State private var editor: BrewMirror?
    @State private var errorText = ""
    @State private var mirrorResults: [String: MirrorProbe.Result] = [:]
    @State private var refresh = 0
    @State private var proxyInvalid = false
    @State private var portAction: PortAction?
    @Environment(\.dismiss) private var dismiss

    init(store: Store) {
        self.store = store
        _draft = State(initialValue: store.preferences)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                heading(tr("通用", "General"), icon: "slider.horizontal.3")
                row(tr("外观模式", "Appearance")) {
                    Segments(selection: $draft.appearance, options: [
                        (.system, tr("跟随系统", "System"), "circle.lefthalf.filled"),
                        (.light, tr("浅色", "Light"), "sun.max"),
                        (.dark, tr("深色", "Dark"), "moon")
                    ])
                }
                row(tr("应用语言", "Language")) {
                    Segments(selection: $draft.language, options: [
                        (.system, tr("跟随系统", "System"), nil),
                        (.chinese, "中文", nil),
                        (.english, "English", nil)
                    ])
                }
                Rule().padding(.vertical, 8)
                heading(tr("本机站点", "Local Sites"), icon: "globe")
                row(tr("站点权限", "Site Access")) {
                    HStack(spacing: 8) {
                        Text("80 / 443 · hosts").monospacedDigit()
                        Text(store.portState.title).font(.uiSmall).foregroundStyle(Color.muted).lineLimit(1)
                        Spacer(minLength: 0)
                        if store.portState.needsApproval {
                            Button(store.portState == .repair ? tr("修复", "Repair") : tr("授权", "Allow")) {
                                portAction = .grant
                            }.buttonStyle(ControlButton())
                        }
                        if store.portState == .granted || store.portState == .repair {
                            Button(tr("撤销", "Revoke")) { portAction = .revoke }.buttonStyle(ControlButton())
                        }
                    }.disabled(store.busy != nil)
                }
                Rule().padding(.vertical, 8)
                heading("Homebrew", icon: "shippingbox")
                if let path = store.brew?.executable.path {
                    row(tr("Brew 路径", "Brew Path")) {
                        Text(path).font(.uiSmall.monospaced()).foregroundStyle(Color.muted).textSelection(.enabled)
                            .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                            .help(path)
                    }
                }
                sourceRow
                proxyFields
                if !errorText.isEmpty {
                    Text(errorText).font(.uiSmall).foregroundStyle(Color.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.padding(.horizontal, 26).padding(.vertical, 22)
            Rule()
            HStack(spacing: 8) {
                Spacer()
                Button(tr("取消", "Cancel")) {
                    draft = store.preferences
                    dismiss()
                }.keyboardShortcut(.cancelAction).buttonStyle(ControlButton())
                Button(tr("保存", "Save")) {
                    do {
                        try store.savePreferences(draft)
                        dismiss()
                    } catch { errorText = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).buttonStyle(ControlButton(primary: true))
            }.padding(.horizontal, 26).frame(height: 60).background(Color.panel)
        }
        .font(.uiBody).foregroundStyle(Color.ink).tint(.brew)
        .frame(width: 516).fixedSize(horizontal: false, vertical: true)
        .background(Color.page)
        .background(InitialWindowFocus())
        .navigationTitle(tr("设置", "Settings"))
        .onAppear { draft = store.preferences; errorText = "" }
        .onChange(of: draft) { _ in errorText = "" }
        .task { await store.checkPortAccess() }
        .alert(portAction == .revoke ? tr("撤销本机端口授权？", "Revoke local port access?") : PortState.promptTitle,
               isPresented: Binding(get: { portAction != nil }, set: { if !$0 { portAction = nil } }),
               presenting: portAction) { action in
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(action == .revoke ? tr("撤销", "Revoke") : tr("授权", "Allow")) {
                Task {
                    errorText = ""
                    do { try await store.changePortAccess(action) }
                    catch is CancellationError { return }
                    catch { errorText = error.localizedDescription }
                }
            }
        } message: { action in
            Text(action == .revoke ? tr("卸载站点助手，保留现有 hosts 记录。再次同步或使用 80、443 时需重新授权。",
                                        "Remove the helper and keep existing hosts entries. Syncing or using ports 80 and 443 again will need approval.") : PortState.promptDetail)
        }
        .task(id: probeRequest) { await checkMirrors(probeRequest) }
        .sheet(item: $editor) { mirror in
            MirrorEditor(draft: mirror, isNew: !draft.customMirrors.contains(where: { $0.id == mirror.id })) {
                try draft.upsert($0)
            }
        }
    }

    private var probeRequest: MirrorProbe.Request {
        MirrorProbe.Request(mirrors: draft.mirrors, proxy: draft.proxy, refresh: refresh)
    }

    @MainActor private func checkMirrors(_ request: MirrorProbe.Request) async {
        #if DEBUG
        guard !CommandLine.arguments.contains("--render-ui") else { return }
        #endif
        proxyInvalid = false
        mirrorResults.removeAll()
        do {
            // A single check after the user finishes editing a proxy address.
            try await Task.sleep(nanoseconds: 300_000_000)
            try await MirrorProbe().check(request) { id, result in
                record(result, for: id, request: request)
            }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled, request == probeRequest { proxyInvalid = true }
        }
    }

    @MainActor private func record(_ result: MirrorProbe.Result, for id: String, request: MirrorProbe.Request) {
        guard !Task.isCancelled, request == probeRequest else { return }
        mirrorResults[id] = result
    }

    private func heading(_ title: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 16).foregroundStyle(Color.brew)
            Text(title).font(.uiBody.weight(.semibold))
        }.frame(height: 20).accessibilityAddTraits(.isHeader)
    }

    private func row<V: View>(_ name: String, @ViewBuilder content: () -> V) -> some View {
        HStack(spacing: 12) {
            Text(name).frame(width: 94, alignment: .leading)
            content().frame(maxWidth: .infinity)
        }.frame(minHeight: 32)
    }

    private var sourceRow: some View {
        let current = draft.selected
        return row(tr("镜像源", "Mirror")) {
            HStack(spacing: 8) {
                MirrorPicker(selection: $draft.mirrorID, current: current, mirrors: draft.mirrors,
                             results: mirrorResults, proxyInvalid: proxyInvalid)
                MiniButton(icon: "arrow.clockwise", hint: tr("重新检测 API 和安装包", "Recheck API and Bottle")) {
                    refresh += 1
                }
                if draft.customMirrors.contains(where: { $0.id == current.id }) {
                    MiniButton(icon: "pencil", hint: tr("编辑镜像源", "Edit Mirror")) { editor = current }
                    MiniButton(icon: "minus", hint: tr("移除镜像源", "Remove Mirror")) { draft.removeMirror(current.id) }
                }
                MiniButton(icon: "plus", hint: tr("添加镜像源", "Add Mirror")) { editor = BrewMirror() }
            }
        }
    }

    @ViewBuilder private var proxyFields: some View {
        let kinds = ProxyProtocol.allCases
        row(tr("使用代理", "Use Proxy")) {
            HStack(spacing: 10) {
                Toggle(tr("使用代理", "Use Proxy"), isOn: $draft.proxy.enabled)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                Spacer()
                HStack(spacing: 10) {
                    Text(tr("协议", "Protocol"))
                    ChoiceField(label: tr("协议", "Protocol"), choices: kinds.map(\.rawValue),
                                index: kinds.firstIndex(of: draft.proxy.kind)) { i in
                        draft.proxy.kind = kinds[i]
                    }.frame(width: 106)
                }.disabled(!draft.proxy.enabled).opacity(draft.proxy.enabled ? 1 : 0.8)
            }
        }
        row(tr("IP 地址", "IP Address")) {
            HStack(spacing: 10) {
                ValueField(label: tr("IP 地址", "IP Address"), value: $draft.proxy.ip, placeholder: "127.0.0.1")
                Text(tr("端口", "Port"))
                ValueField(label: tr("端口", "Port"), value: $draft.proxy.port, placeholder: "7890")
                    .frame(width: 106)
            }
        }.disabled(!draft.proxy.enabled).opacity(draft.proxy.enabled ? 1 : 0.8)
    }
}

private struct MirrorPicker: View {
    @Binding var selection: String
    let current: BrewMirror
    let mirrors: [BrewMirror]
    let results: [String: MirrorProbe.Result]
    let proxyInvalid: Bool
    @State private var open = false

    var body: some View {
        let status = mirrorStatus(results[current.id], proxyInvalid: proxyInvalid)
        Button { open = true } label: {
            ChoiceLabel(title: current.name, detail: status)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tr("镜像源", "Mirror"))
        .accessibilityValue(current.name + " " + status)
        .help(current.bottles.isEmpty ? current.name : current.bottles)
        .popover(isPresented: $open) {
            MirrorList(selection: selection, mirrors: mirrors, results: results, proxyInvalid: proxyInvalid) { id in
                selection = id
                open = false
            }
        }
    }
}

private func mirrorStatus(_ result: MirrorProbe.Result?, proxyInvalid: Bool) -> String {
    if proxyInvalid { return tr("检查代理", "Check proxy") }
    guard let result else { return tr("检测中…", "Checking…") }
    switch (result.api, result.bottle) {
    case (true, true): return "\(result.milliseconds) ms"
    case (false, true): return tr("API 检测失败", "API failed")
    case (true, false): return tr("安装包检测失败", "Bottle failed")
    case (false, false): return tr("不可用", "Unavailable")
    }
}

struct MirrorList: View {
    let selection: String
    let mirrors: [BrewMirror]
    let results: [String: MirrorProbe.Result]
    let proxyInvalid: Bool
    let choose: (String) -> Void
    @State private var hover: String?

    init(selection: String, mirrors: [BrewMirror], results: [String: MirrorProbe.Result],
         proxyInvalid: Bool = false, choose: @escaping (String) -> Void = { _ in }) {
        self.selection = selection
        self.mirrors = mirrors
        self.results = results
        self.proxyInvalid = proxyInvalid
        self.choose = choose
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(MirrorProbe.sorted(mirrors, by: results)) { mirror in
                    let selected = mirror.id == selection
                    Button { choose(mirror.id) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark").font(.uiSmall.bold())
                                .foregroundStyle(Color.brew).opacity(selected ? 1 : 0)
                            Text(mirror.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(mirrorStatus(results[mirror.id], proxyInvalid: proxyInvalid)).font(.uiSmall.monospacedDigit())
                                .foregroundStyle(results[mirror.id]?.available == true ? Color.good : Color.muted)
                                .fixedSize()
                        }
                        .padding(.horizontal, 12).frame(height: 32)
                        .background(hover == mirror.id ? Color.faint : selected ? Color.selection : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(mirror.bottles.isEmpty ? mirror.name : mirror.bottles)
                    .onHover { hover = $0 ? mirror.id : nil }
                }
            }.padding(.vertical, 4)
        }
        .frame(width: 344, height: CGFloat(min(mirrors.count, 10) * 32 + 8))
        .font(.uiBody).foregroundStyle(Color.ink).background(Color.page)
    }
}

private struct Segments<Option: Hashable>: View {
    @Binding var selection: Option
    let options: [(value: Option, label: String, icon: String?)]

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4)
        HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                let item = options[index]
                let selected = item.value == selection
                if index > 0 { Rectangle().fill(Color.outline).frame(width: 1) }
                Button { selection = item.value } label: {
                    HStack(spacing: 6) {
                        if let icon = item.icon { Image(systemName: icon).accessibilityHidden(true) }
                        Text(item.label).fontWeight(selected ? .medium : .regular)
                    }
                    .foregroundStyle(selected ? Color.brew : Color.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(selected ? Color.selection : Color.input)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.frame(height: 32).clipShape(shape).overlay(shape.strokeBorder(Color.outline))
    }
}

struct MirrorEditor: View {
    @State var draft: BrewMirror
    let isNew: Bool
    let commit: (BrewMirror) throws -> Void
    @State private var errorText = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? tr("添加镜像源", "Add Mirror") : tr("编辑镜像源", "Edit Mirror"))
                .font(.uiTitle).padding(.horizontal, 24).frame(height: 62)
            Rule()
            VStack(alignment: .leading, spacing: 12) {
                FieldRow(tr("名称", "Name")) {
                    ValueField(label: tr("名称", "Name"), value: $draft.name, placeholder: tr("镜像源名称", "Mirror name"))
                }
                FieldRow("Bottles") {
                    ValueField(label: "Bottles", value: $draft.bottles, placeholder: "https://mirror.example/homebrew-bottles")
                }
                FieldRow("API") {
                    ValueField(label: "API", value: $draft.api,
                               placeholder: tr("默认使用 Bottles 地址 + /api", "Defaults to the Bottles URL + /api"))
                }
                if !errorText.isEmpty {
                    Text(errorText).font(.uiSmall).foregroundStyle(Color.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.padding(.horizontal, 24).padding(.vertical, 20)
            Rule()
            HStack(spacing: 8) {
                Spacer()
                Button(tr("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction).buttonStyle(ControlButton())
                Button(tr("完成", "Done")) {
                    do { try commit(draft); dismiss() }
                    catch { errorText = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).buttonStyle(ControlButton(primary: true))
            }.padding(.horizontal, 24).frame(height: 60).background(Color.panel)
        }.frame(width: 490).fixedSize(horizontal: false, vertical: true)
            .background(Color.page).font(.uiBody).foregroundStyle(Color.ink)
            .onChange(of: draft) { _ in errorText = "" }
    }
}
