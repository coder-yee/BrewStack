import SwiftUI
import BrewCore

struct PHPManager: View {
    @ObservedObject var store: Store

    @State private var extensions: PHPVersion?
    @State private var editing: PHPVersion?
    @State private var launching = false
    @State private var removing: PHPRemoval?
    private var controlWidth: CGFloat { store.preferences.language.resolved() == .chinese ? 175 : 204 }

    var body: some View {
        let versions = store.installedPHP
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(tr("已安装版本", "Installed Version")).frame(width: 139, alignment: .leading)
                Text(tr("安装目录", "Installation Folder"))
                Spacer()
                Text(tr("操作", "Actions")).frame(width: controlWidth, alignment: .leading)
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
        .alert(tr("卸载 PHP \(removing?.version ?? "")？", "Uninstall PHP \(removing?.version ?? "")?"),
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { target in
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("卸载", "Uninstall"), role: .destructive) {
                store.uninstallPHP(target)
            }.disabled(store.busy != nil)
        } message: { target in
            Text(tr("将永久删除此版本的安装目录、php.ini、扩展和运行文件。其他 PHP 版本和站点文件会保留。",
                    "Permanently delete this installation, its php.ini, extensions and runtime files. Other PHP versions and site files will be kept.")
                 + "\n\n" + target.prefix.path)
        }
    }

    private func controls(_ php: PHPVersion) -> some View {
        HStack(spacing: 8) {
            Button(tr("扩展", "Extensions")) { extensions = php }
                .buttonStyle(ControlButton()).help(tr("管理扩展", "Manage Extensions"))
            Button("php.ini") { editing = php }
                .buttonStyle(ControlButton()).help(tr("编辑 php.ini", "Edit php.ini"))
            MoreActions(title: tr("\(php.title) 的更多操作", "More actions for \(php.title)")) {
                Button(tr("启动命令行", "Open Terminal")) {
                    launching = true
                    Task {
                        defer { launching = false }
                        do { try await store.openPHPCLI(php) }
                        catch { store.problem = error.localizedDescription }
                    }
                }
                Button(tr("打开安装目录", "Open Installation Folder")) { store.reveal(php.prefix) }
                if let target = store.phpRemoval(for: php) {
                    Divider()
                    Button(tr("卸载…", "Uninstall…"), role: .destructive) { removing = target }
                }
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
