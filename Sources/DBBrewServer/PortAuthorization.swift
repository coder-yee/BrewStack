import BrewCore
import Foundation

enum PortAction { case grant, revoke }

enum PortState {
    case checking, direct, pending, granted, repair

    var needsApproval: Bool { self == .pending || self == .repair }
    var title: String {
        switch self {
        case .checking: return tr("检测中…", "Checking…")
        case .direct: return tr("无需授权", "No approval needed")
        case .pending: return tr("未授权", "Not enabled")
        case .granted: return tr("已授权", "Enabled")
        case .repair: return tr("需重新授权", "Reapproval needed")
        }
    }
    static var promptTitle: String {
        tr("授权本机端口和域名同步？", "Allow local ports and domain sync?")
    }
    static var promptDetail: String {
        tr("站点助手允许 DB Brew 使用本机 80、443 端口，并在 /etc/hosts 的专属区域将已配置的站点域名指向 127.0.0.1。可在设置中撤销。",
           "The helper lets DB Brew use local ports 80 and 443 and map configured site names to 127.0.0.1 in its own /etc/hosts block. Revoke access in Settings.")
    }

    static func inspect(installed: Bool, required: Bool, ping: () async -> Bool) async -> Self {
        guard installed else { return required ? .pending : .direct }
        return await ping() ? .granted : .repair
    }
}

extension Store {
    private static let skippedKey = "deferredSiteAccessV2"

    // Only the decision to defer is a preference. A positive grant must always
    // be verified against the registered helper and this process's signature.
    func checkPortAccess(atLaunch: Bool = false) async {
        #if DEBUG
        guard !CommandLine.arguments.contains("--render-ui") else { return }
        #endif
        portCheckID &+= 1
        let id = portCheckID
        let state = await PortState.inspect(installed: PortInstaller.installed, required: PortAccess.required || !FileManager.default.isWritableFile(atPath: "/private/etc/hosts"),
                                            ping: PortAccess.authorized)
        guard id == portCheckID, !Task.isCancelled else { return }
        portState = state
        if atLaunch && state == .granted { scheduleHostsSync() }
        if atLaunch && state.needsApproval && problem == nil && busy == nil &&
            !UserDefaults.standard.bool(forKey: Self.skippedKey) {
            showPortPrompt = true
        }
    }

    func deferPortAccess() {
        pendingWeb = nil
        UserDefaults.standard.set(true, forKey: Self.skippedKey)
    }

    func confirmPortAccess() {
        let web = pendingWeb
        pendingWeb = nil
        Task {
            do {
                try await changePortAccess(.grant)
                if let web, workspace.services.contains(web.item) {
                    start(web.item, restarting: web.restart, enabling: web.enableSite)
                }
            } catch is CancellationError {
                deferPortAccess()
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    func changePortAccess(_ action: PortAction) async throws {
        guard busy == nil else { throw Problem(tr("请等待当前操作结束。", "Wait for the current operation to finish.")) }
        if action == .revoke, workspace.services.contains(where: {
            $0.engine == .nginx && active.contains($0.id) && $0.listeningPorts.contains(where: PortAccess.ports.contains)
        }) {
            throw Problem(tr("请先停止使用 80 或 443 的 HTTP 服务。", "Stop HTTP services using port 80 or 443 first."))
        }
        portCheckID &+= 1
        busy = tr("正在更新站点权限…", "Updating site access…")
        defer { busy = nil }
        await hostsJob?.value
        do { try await PortInstaller.run(remove: action == .revoke) }
        catch {
            await checkPortAccess()
            throw error
        }
        UserDefaults.standard.set(action == .revoke, forKey: Self.skippedKey)
        await checkPortAccess()
        if action == .grant && portState != .granted {
            throw Problem(tr("站点助手未响应。请在系统设置中允许 DB Brew 后台运行，再点「修复」。",
                             "Site helper did not respond. Allow DB Brew in System Settings under Login Items, then click Repair."))
        }
        if action == .grant { try await syncConfiguredHosts() }
    }
}
