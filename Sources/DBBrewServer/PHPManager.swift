import SwiftUI
import BrewCore

struct PHPManager: View {
    @ObservedObject var store: Store

    @State private var extensions: PHPVersion?
    @State private var editing: PHPVersion?
    @State private var launching = false
    private var controlWidth: CGFloat { store.preferences.language.resolved() == .chinese ? 213 : 242 }

    var body: some View {
        let versions = store.installedPHP
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(tr("已安装版本", "Installed Version")).frame(width: 139, alignment: .leading)
                Text(tr("安装目录", "Installation Folder"))
                Spacer()
                Text(tr("管理", "Manage")).frame(width: controlWidth, alignment: .leading)
            }.font(.uiSmall).foregroundStyle(Color.muted).frame(height: 34)
            Rule()
            if versions.isEmpty {
                VStack(spacing: 12) {
                    Mark(engine: .php)
                    Text(tr("尚未安装 PHP", "No PHP versions installed")).foregroundStyle(Color.muted)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(versions) { version in
                            HStack(spacing: 12) {
                                HStack(spacing: 12) {
                                    Mark(engine: .php)
                                    Text(version.title).font(.uiBody.weight(.semibold)).monospacedDigit()
                                }.frame(width: 139, alignment: .leading).help(version.formula)
                                Text(version.prefix.path).foregroundStyle(Color.muted)
                                    .lineLimit(1).truncationMode(.middle).help(version.prefix.path)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                controls(version)
                            }.frame(height: 60)
                            Rule()
                        }
                    }
                }
            }
        }.padding(.horizontal, 28)
        .sheet(item: $extensions) { version in
            PHPExtensions(store: store, php: version)
        }
        .sheet(item: $editing) { version in
            PHPIniEditor(store: store, php: version)
        }
    }

    private func controls(_ php: PHPVersion) -> some View {
        HStack(spacing: 8) {
            Button(tr("扩展", "Extensions")) { extensions = php }
                .buttonStyle(ControlButton()).help(tr("管理扩展", "Manage Extensions"))
            Button("php.ini") { editing = php }
                .buttonStyle(ControlButton()).help(tr("编辑 php.ini", "Edit php.ini"))
            MiniButton(icon: "terminal", hint: tr("启动命令行", "Open Terminal")) {
                launching = true
                Task {
                    defer { launching = false }
                    do { try await store.openPHPCLI(php) }
                    catch { store.problem = error.localizedDescription }
                }
            }
            MiniButton(icon: "folder", hint: tr("打开安装目录", "Open Installation Folder")) {
                store.reveal(php.prefix)
            }
        }.frame(width: controlWidth, alignment: .leading)
        .disabled(store.busy != nil || launching)
    }
}

// Both the manager and a site editor use the same on-demand search and confirmation.
struct PHPInstallButton: View {
    @ObservedObject var store: Store
    var primary = false
    var willInstall: ((String) -> Void)?
    @State private var menu = false
    @State private var candidate: String?

    var body: some View {
        let action = SectionID.php.action
        AddButton(title: action, primary: primary) { menu = true }
            .disabled(store.busy != nil || store.brew == nil)
            .popover(isPresented: $menu, arrowEdge: .bottom) {
                VersionMenu(store: store, engine: .php, selected: "", installOnly: true) { name in
                    menu = false
                    candidate = name
                }
            }
            .alert(Request.install(candidate ?? "").title, isPresented: Binding(
                get: { candidate != nil }, set: { if !$0 { candidate = nil } }
            ), presenting: candidate) { name in
                Button(tr("取消", "Cancel"), role: .cancel) {}
                Button(tr("安装", "Install")) {
                    willInstall?(name)
                    store.perform(.install(name))
                }.disabled(store.busy != nil || store.brew == nil)
            } message: { name in Text(Request.install(name).detail) }
    }
}
