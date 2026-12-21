import Foundation
import PortClient

public enum Hosts {
    // macOS resolves localhost itself. Only custom names belong in our block.
    // An empty payload still removes any previously managed aliases.
    private static func payload(for sites: [Site]) throws -> Data {
        try ManagedHosts.payload(sites.compactMap { $0.isLocalhost ? nil : $0.host })
    }

    static func render(existing: String, sites: [Site]) throws -> String {
        do {
            let body = try payload(for: sites)
            return String(decoding: try ManagedHosts.updated(Data(existing.utf8), payload: body), as: UTF8.self)
        } catch let error as ManagedHosts.Failure { throw problem(error) }
    }

    private static func problem(_ error: ManagedHosts.Failure) -> Problem {
        if case let .conflict(name) = error {
            return Problem(tr("hosts 中已存在 \(name) 的手动映射，未覆盖。",
                              "The hosts file already has a manual entry for \(name). It was left unchanged."))
        }
        return problem(error.code)
    }

    private static func problem(_ code: Int32) -> Problem {
        switch code {
        case EINVAL, E2BIG:
            return Problem(tr("请检查站点域名及数量。", "Check the site names and their total length."))
        case EEXIST, EAGAIN:
            return Problem(tr("hosts 有冲突或正在被修改，请检查后重新同步。", "The hosts file changed or has a conflict. Check it and retry."))
        case EILSEQ:
            return Problem(tr("hosts 格式或 DB Brew 管理区异常，已取消同步。", "The hosts file or its DB Brew block is malformed. Sync canceled."))
        case ENOTCONN, EPERM, EPROTO, ETIMEDOUT:
            return Problem(tr("无法连接站点助手，请在设置中重新授权。", "Cannot contact the site helper. Renew access in Settings."))
        default:
            return Problem(tr("无法更新 /etc/hosts。", "Could not update /etc/hosts. ") + String(cString: strerror(code)))
        }
    }

    public static func sync(_ sites: [Site]) async throws {
        let url = URL(fileURLWithPath: "/private/etc/hosts")
        let payload: Data
        do {
            payload = try self.payload(for: sites)
            // The app checks for conflicts first so a message can name the exact host.
            // The helper reads the file itself and independently validates every change.
            let original = try Data(contentsOf: url)
            guard try ManagedHosts.updated(original, payload: payload) != original else { return }
        } catch let error as ManagedHosts.Failure { throw problem(error) }
        try Task.checkCancellation()
        let error: Int32 = await withCheckedContinuation { callback in
            payload.withUnsafeBytes { data in
                dbb_request_hosts(data.baseAddress, data.count) { callback.resume(returning: $0) }
            }
        }
        guard error == 0 else { throw problem(error) }
        let actual = try Data(contentsOf: url)
        guard (try? ManagedHosts.updated(actual, payload: payload)) == actual else { throw problem(EAGAIN) }
    }
}
