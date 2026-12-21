import SwiftUI
import BrewCore

struct SiteRowDetails {
    let domain: String
    let type: String
    let ports: String
    let location: String
    let address: String
    let isEnabled: Bool
    let needsTrust: Bool
    let https: Bool
    let isProxy: Bool
    let portDescription: String

    init(site: Site, service: Instance, phpVersion: String?, needsTrust: Bool) {
        domain = site.host
        https = site.https
        isEnabled = site.isEnabled
        self.needsTrust = site.isEnabled && site.https && needsTrust
        let port = site.https ? service.tlsPort : service.port
        let suffix = port == (site.https ? 443 : 80) ? "" : ":\(port)"
        address = (site.https ? "https" : "http") + "://" + site.host + suffix
        ports = site.https ? "\(service.port) / \(service.tlsPort)" : String(service.port)
        portDescription = "HTTP \(service.port)" + (site.https ? " · HTTPS \(service.tlsPort)" : "")
        isProxy = site.proxyPort != nil
        if let target = site.proxyPort {
            type = tr("反向代理", "Reverse Proxy")
            location = "127.0.0.1:\(target)"
        } else {
            type = site.php.isEmpty ? tr("静态", "Static") : (phpVersion ?? "PHP")
            location = site.root
        }
    }
}

struct SiteTableRow: View {
    let details: SiteRowDetails
    let serviceRunning: Bool
    let busy: Bool
    let needsInstall: Bool
    let canStart: Bool
    let toggle: () -> Void
    let changeStartup: () -> Void
    let visit: () -> Void
    let reveal: () -> Void
    let edit: () -> Void
    let remove: () -> Void
    @State private var confirmRemoval = false
    @State private var hovering = false
    @State private var pathHover = false

    private var running: Bool { serviceRunning && details.isEnabled }
    private var toggleTitle: String {
        if running { return tr("停止 \(details.domain)", "Stop \(details.domain)") }
        if needsInstall { return tr("安装所需组件", "Install Requirements") }
        return serviceRunning ? tr("启动 \(details.domain)", "Start \(details.domain)")
            : tr("启动 Nginx 和 \(details.domain)", "Start Nginx and \(details.domain)")
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @ViewBuilder private var domain: some View {
        let label = HStack(spacing: 7) {
            Image(systemName: details.needsTrust ? "lock.trianglebadge.exclamationmark" :
                    details.https ? "lock.fill" : "globe")
                .font(.uiSmall).foregroundStyle(details.needsTrust ? Color.warning : Color.muted)
                .frame(width: 14)
            Text(details.domain).font(.uiBody.weight(.semibold))
                .foregroundStyle(running ? Color.brew : Color.ink)
                .lineLimit(1).truncationMode(.middle)
        }.contentShape(Rectangle())
        if running {
            Button(action: visit) { label }.buttonStyle(.plain)
                .disabled(details.needsTrust && busy).help(details.address)
                .accessibilityLabel(details.needsTrust
                    ? tr("信任 \(details.domain) 证书", "Trust \(details.domain) Certificate")
                    : tr("打开 \(details.address)", "Open \(details.address)"))
        } else {
            label.help(details.address)
        }
    }

    private var path: some View {
        let display = details.isProxy ? details.location : (details.location as NSString).abbreviatingWithTildeInPath
        return HStack(spacing: 7) {
            Image(systemName: details.isProxy ? "arrow.triangle.branch" : "folder").frame(width: 14)
            Text(display).lineLimit(1).truncationMode(.middle)
        }
        .font(.uiSmall).foregroundStyle(pathHover ? Color.brew : Color.muted)
        .contentShape(Rectangle()).help(details.location)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            RunButton(running: running, needsInstall: needsInstall, action: toggle)
                .help(toggleTitle).accessibilityLabel(toggleTitle)
                .disabled(!running && !canStart)
            MiniButton(icon: "pencil", hint: tr("编辑站点 \(details.domain)", "Edit site \(details.domain)"), action: edit)
            MiniButton(icon: "trash", hint: tr("移除站点 \(details.domain)", "Remove site \(details.domain)")) {
                confirmRemoval = true
            }
        }
        .frame(width: ServiceColumns.actions(true)).disabled(busy)
    }

    var body: some View {
        HStack(spacing: ServiceColumns.gap) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: ServiceColumns.gap) {
                    domain.frame(maxWidth: .infinity, alignment: .leading)
                    Text(details.type).lineLimit(1).truncationMode(.middle).help(details.type)
                        .frame(width: ServiceColumns.version, alignment: .leading)
                    Text(details.ports).lineLimit(1).frame(width: ServiceColumns.port, alignment: .leading)
                        .help(details.portDescription).accessibilityLabel(details.portDescription)
                }
                if details.isProxy {
                    path
                } else {
                    Button(action: reveal) { path }.buttonStyle(.plain)
                        .onHover { pathHover = $0 }
                        .accessibilityLabel(tr("打开站点目录 \(details.location)", "Open site folder \(details.location)"))
                }
            }
            .padding(.leading, 12).frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Status(running: running, installed: !needsInstall)
                if details.needsTrust {
                    Button(tr("信任证书…", "Trust TLS…"), action: visit)
                        .buttonStyle(.plain).font(.uiSmall).foregroundStyle(Color.warning).disabled(busy)
                } else if !serviceRunning && details.isEnabled {
                    Text(tr("随服务启动", "With Nginx")).font(.uiSmall).foregroundStyle(Color.muted)
                        .lineLimit(1).help(tr("随 Nginx 启动", "Starts with Nginx"))
                }
            }.frame(width: ServiceColumns.status, alignment: .leading)
            actions
        }
        .font(.uiBody.monospacedDigit()).foregroundStyle(Color.ink)
        .frame(height: ServiceColumns.height)
        .background(hovering ? Color.faint : Color.clear).contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            Button(tr("编辑站点…", "Edit Site…"), action: edit).disabled(busy)
            Button(toggleTitle, action: toggle).disabled(busy || (!running && !canStart))
            if !serviceRunning {
                Toggle(tr("随 Nginx 启动", "Start with Nginx"),
                       isOn: Binding(get: { details.isEnabled }, set: { _ in changeStartup() })).disabled(busy)
            }
            Divider()
            Button(tr("复制站点地址", "Copy Site URL")) { copy(details.address) }
            Button(details.isProxy ? tr("复制代理目标", "Copy Proxy Target") : tr("复制站点路径", "Copy Site Path")) {
                copy(details.location)
            }
            Divider()
            Button(tr("移除站点…", "Remove Site…"), role: .destructive) { confirmRemoval = true }.disabled(busy)
        }
        .alert(tr("移除站点“\(details.domain)”？", "Remove site “\(details.domain)”?"), isPresented: $confirmRemoval) {
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("移除站点", "Remove Site"), role: .destructive, action: remove).disabled(busy)
        } message: {
            Text(tr("仅移除站点配置，保留项目目录和所有文件。", "Only the site configuration will be removed. The project folder and all files will be kept."))
        }
    }
}
