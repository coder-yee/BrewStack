import Foundation
import Darwin

/// An immutable snapshot for one operation, including its subcommands and retries.
public struct BrewNetwork: Equatable, Sendable {
    public let api: String?
    public let bottles: String?
    public let proxy: String?

    public init(api: String? = nil, bottles: String? = nil, proxy: String? = nil) {
        self.api = api
        self.bottles = bottles
        self.proxy = proxy
    }

    /// A TCP handshake only. An open port says nothing about authentication or forwarding.
    public func proxyIssue() async -> String? {
        guard let proxy, !Task.isCancelled else { return nil }
        let invalid = tr("请在设置中检查代理 IP 和端口。", "Check the proxy IP address and port in Settings.")
        guard let url = URLComponents(string: proxy), let scheme = url.scheme?.lowercased(),
              let kind = ["http": "HTTP", "https": "HTTPS", "socks5h": "SOCKS5", "socks5": "SOCKS5"][scheme],
              let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              !host.utf8.contains(0), let number = url.port, let port = UInt16(exactly: number), port > 0
        else { return invalid }
        let reachable: Bool? = await withCheckedContinuation { reply in
            DispatchQueue.global(qos: .utility).async {
                reply.resume(returning: Self.check(host: host, port: port))
            }
        }
        guard let reachable else { return invalid }
        guard !reachable, !Task.isCancelled else { return nil }
        let endpoint = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        return tr("无法连接到 \(kind) 代理 \(endpoint)。请启动代理服务，或在应用设置中检查代理地址和端口。",
                  "Could not connect to the \(kind) proxy at \(endpoint). Start the proxy or check its address and port in Settings.")
    }

    private static func check(host: String, port: UInt16) -> Bool? {
        var ipv4 = sockaddr_in()
        if inet_pton(AF_INET, host, &ipv4.sin_addr) == 1 {
            ipv4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            ipv4.sin_family = sa_family_t(AF_INET)
            ipv4.sin_port = port.bigEndian
            return probe(&ipv4, family: AF_INET)
        }
        var ipv6 = sockaddr_in6()
        guard inet_pton(AF_INET6, host, &ipv6.sin6_addr) == 1 else { return nil }
        ipv6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        ipv6.sin6_family = sa_family_t(AF_INET6)
        ipv6.sin6_port = port.bigEndian
        return probe(&ipv6, family: AF_INET6)
    }

    private static func probe<A>(_ address: inout A, family: Int32) -> Bool {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<A>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&event, 1, 1_200) == 1 else { return false }
        var code: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size) == 0 && code == 0
    }

    func environment(_ inherited: [String: String]) -> [String: String] {
        var env = inherited
        if let api { env["HOMEBREW_API_DOMAIN"] = api }
        if let bottles {
            // The general artifact override takes precedence over a bottle-specific mirror.
            env["HOMEBREW_ARTIFACT_DOMAIN"] = nil
            env["HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK"] = nil
            env["HOMEBREW_BOTTLE_DOMAIN"] = bottles
        }
        if let proxy {
            for name in ["http_proxy", "https_proxy", "all_proxy"] {
                env[name] = proxy
                env[name.uppercased()] = proxy
            }
            env["no_proxy"] = nil
            env["NO_PROXY"] = nil
            // An existing Git http.proxy may override curl's environment. Append a
            // process-only override without changing Git files or existing entries.
            if let count = Int(env["GIT_CONFIG_COUNT"] ?? "0"), count >= 0, count < Int.max {
                env["GIT_CONFIG_KEY_\(count)"] = "http.proxy"
                env["GIT_CONFIG_VALUE_\(count)"] = proxy
                env["GIT_CONFIG_COUNT"] = String(count + 1)
            }
        } else {
            // A GUI launched from a shell can inherit proxies even with the switch off.
            for name in ["http_proxy", "https_proxy", "all_proxy"] {
                env[name] = nil
                env[name.uppercased()] = nil
            }
            env["NO_PROXY"] = "*"
            env["no_proxy"] = "*"
        }
        return env
    }
}
