import SwiftUI
import BrewCore

/// The sheet only owns a draft of the selected site, never the whole service.
struct SiteEditor: View {
    struct Target: Identifiable {
        let serviceID: UUID
        let serviceName: String
        let site: Site?
        var id: UUID { site?.id ?? serviceID }

        init(service: Instance, site: Site? = nil) {
            serviceID = service.id
            serviceName = service.name
            self.site = site
        }
    }

    @ObservedObject var store: Store
    let target: Target
    @State private var draft: Site
    @State private var saving = false
    @State private var pendingPHP: String?
    @State private var installFailed = false
    @State private var showLog = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(store: Store, target: Target) {
        self.store = store
        self.target = target
        _draft = State(initialValue: target.site ?? Site(host: "", root: "", php: ""))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "globe").font(.uiTitle).foregroundStyle(Color.brew)
                Text(target.site == nil ? tr("添加站点", "Add Site") : tr("编辑站点", "Edit Site"))
                    .font(.uiTitle).fixedSize()
                Spacer()
                Text(target.serviceName).foregroundStyle(Color.muted).lineLimit(1)
            }.padding(.horizontal, 24).frame(height: 56)
            Rule()
            VStack(alignment: .leading, spacing: 12) {
                SiteFields(store: store, site: $draft) { formula in
                    pendingPHP = formula
                    installFailed = false
                    error = nil
                }
                .disabled(saving || pendingPHP != nil)
                if let error {
                    Text(error).font(.uiSmall).foregroundStyle(Color.warning)
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled).help(error)
                }
            }.padding(22)
            Rule()
            HStack(spacing: 8) {
                if let message = store.busy {
                    ProgressView().controlSize(.small)
                    Text(message).font(.uiSmall).foregroundStyle(Color.muted).lineLimit(1)
                }
                if pendingPHP != nil || installFailed {
                    Button(tr("日志", "Log")) { showLog = true }.buttonStyle(ControlButton())
                }
                Spacer(minLength: 0)
                Button(tr("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction).buttonStyle(ControlButton()).disabled(saving)
                Button(tr("保存", "Save")) { save() }
                    .keyboardShortcut(.defaultAction).buttonStyle(ControlButton(primary: true))
                    .disabled(saving || store.busy != nil || draft == target.site || draft.host.isEmpty || draft.php == "pending")
            }.padding(.horizontal, 22).frame(height: 62).background(Color.panel)
        }
        .frame(width: 560).fixedSize(horizontal: false, vertical: true)
        .font(.uiBody).foregroundStyle(Color.ink).background(Color.page)
        .interactiveDismissDisabled(saving)
        .sheet(isPresented: $showLog) { LogView(url: store.installLog) }
        .onChange(of: store.busy) { busy in
            guard busy == nil, let formula = pendingPHP else { return }
            pendingPHP = nil
            if let message = store.problem {
                store.problem = nil
                error = message
                installFailed = true
            } else if let version = store.installedSelection(for: formula) {
                draft.php = version.formula
            }
        }
    }

    private func save() {
        guard !saving, store.busy == nil else { return }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                if let original = target.site {
                    try await store.saveSite(draft, replacing: original, in: target.serviceID)
                } else {
                    try await store.addSite(draft, in: target.serviceID)
                }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
