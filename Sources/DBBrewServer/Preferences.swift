import SwiftUI
import BrewCore
import Darwin

enum AppAppearance: String, Codable, CaseIterable {
    case system, light, dark

    var scheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum ProxyProtocol: String, Codable, CaseIterable, Sendable {
    case http = "HTTP", https = "HTTPS", socks5 = "SOCKS5"

    var scheme: String { self == .socks5 ? "socks5h" : rawValue.lowercased() }
}

struct BrewProxy: Codable, Equatable, Sendable {
    var enabled = false
    var kind: ProxyProtocol = .http
    var ip = "127.0.0.1"
    var port = "7890"

    var normalized: Self {
        var copy = self
        copy.ip = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.port = port.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }

    func endpoint() throws -> String? {
        guard enabled else { return nil }
        var ipv4 = in_addr(), ipv6 = in6_addr()
        let host: String
        guard !ip.utf8.contains(0) else { throw invalidIP }
        if inet_pton(AF_INET, ip, &ipv4) == 1 { host = ip }
        else if inet_pton(AF_INET6, ip, &ipv6) == 1 { host = "[\(ip)]" }
        else { throw invalidIP }
        guard port.utf8.allSatisfy({ (48...57).contains($0) }), let number = UInt16(port), number > 0 else {
            throw Problem(tr("端口应在 1 到 65535 之间。", "Enter a port between 1 and 65535."))
        }
        return "\(kind.scheme)://\(host):\(number)"
    }

    private var invalidIP: Problem {
        Problem(tr("请输入有效的 IPv4 或 IPv6 地址。", "Enter a valid IPv4 or IPv6 address."))
    }
}

struct BrewMirror: Identifiable, Codable, Equatable, Sendable {
    var id = UUID().uuidString
    var name = ""
    var bottles = ""
    var api = ""

    static var presets: [Self] {
        [
            Self(id: "default", name: tr("Homebrew 默认源", "Homebrew Default")),
            Self(id: "tuna", name: tr("清华大学 TUNA", "Tsinghua University · TUNA"),
                 bottles: "https://mirrors.tuna.tsinghua.edu.cn/homebrew-bottles"),
            Self(id: "ustc", name: tr("中国科学技术大学 USTC", "USTC"),
                 bottles: "https://mirrors.ustc.edu.cn/homebrew-bottles"),
            Self(id: "bfsu", name: tr("北京外国语大学 BFSU", "BFSU"),
                 bottles: "https://mirrors.bfsu.edu.cn/homebrew-bottles"),
            Self(id: "nju", name: tr("南京大学 NJU", "Nanjing University"),
                 bottles: "https://mirrors.nju.edu.cn/homebrew-bottles"),
            Self(id: "zju", name: tr("浙江大学 ZJU", "Zhejiang University"),
                 bottles: "https://mirrors.zju.edu.cn/homebrew-bottles"),
            Self(id: "hit", name: tr("哈尔滨工业大学 HIT", "Harbin Institute of Technology"),
                 bottles: "https://mirrors.hit.edu.cn/homebrew-bottles"),
            Self(id: "sjtu", name: tr("上海交通大学 SJTU", "Shanghai Jiao Tong University"),
                 bottles: "https://mirror.sjtu.edu.cn/homebrew-bottles"),
            Self(id: "tencent", name: tr("腾讯云", "Tencent Cloud"),
                 bottles: "https://mirrors.cloud.tencent.com/homebrew-bottles"),
            Self(id: "cernet", name: tr("教育网 CERNET", "CERNET"),
                 bottles: "https://mirrors.cernet.edu.cn/homebrew-bottles")
        ]
    }

    var apiURL: String? {
        if !api.isEmpty { return api }
        return bottles.isEmpty ? nil : bottles + "/api"
    }

    func validated() throws -> Self {
        var result = self
        result.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: id) != nil, !result.name.isEmpty, result.name.count <= 60,
              !result.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw Problem(tr("请输入镜像源名称，最多 60 个字符。", "Enter a mirror name of up to 60 characters."))
        }
        result.bottles = try Self.checkURL(bottles)
        result.api = api.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : try Self.checkURL(api)
        return result
    }

    private static func checkURL(_ text: String) throws -> String {
        var address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while address.last == "/" { address.removeLast() }
        guard address.count <= 2048, address.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              address.rangeOfCharacter(from: .controlCharacters) == nil, !address.contains("\\"),
              let url = URLComponents(string: address), let scheme = url.scheme?.lowercased(),
              ["https", "http"].contains(scheme), let host = url.host, !host.isEmpty,
              url.url != nil, (1...65535).contains(url.port ?? 443),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw Problem(tr("请输入有效的 HTTP 或 HTTPS 镜像地址，不含账号、参数或片段。",
                             "Enter an HTTP or HTTPS mirror URL without credentials, a query or a fragment."))
        }
        return address
    }
}

struct AppPreferences: Codable, Equatable {
    var appearance: AppAppearance = .system
    var language: AppLanguage = .system
    var mirrorID = "default"
    var customMirrors: [BrewMirror] = []
    var proxy = BrewProxy()

    var mirrors: [BrewMirror] { BrewMirror.presets + customMirrors }
    var selected: BrewMirror { mirrors.first { $0.id == mirrorID } ?? BrewMirror.presets[0] }

    mutating func upsert(_ mirror: BrewMirror) throws {
        let value = try mirror.validated()
        guard !mirrors.contains(where: { $0.id != value.id && $0.name.lowercased() == value.name.lowercased() }) else {
            throw Problem(tr("镜像源名称重复。", "Choose a different mirror name."))
        }
        if let index = customMirrors.firstIndex(where: { $0.id == value.id }) {
            customMirrors[index] = value
        } else { customMirrors.append(value) }
        mirrorID = value.id
    }

    mutating func removeMirror(_ id: String) {
        guard customMirrors.contains(where: { $0.id == id }) else { return }
        customMirrors.removeAll { $0.id == id }
        if mirrorID == id { mirrorID = "default" }
    }

    func network() throws -> BrewNetwork {
        let mirror = selected
        return BrewNetwork(api: mirror.apiURL, bottles: mirror.bottles.isEmpty ? nil : mirror.bottles,
                           proxy: try proxy.endpoint())
    }

    private func validated() throws -> AppPreferences {
        var result = self
        result.proxy = proxy.normalized
        _ = try result.proxy.endpoint()
        result.customMirrors = try customMirrors.map { try $0.validated() }
        guard Set(result.mirrors.map(\.id)).count == result.mirrors.count,
              result.selected.id == mirrorID else {
            throw Problem(tr("请重新选择镜像源。", "Select a valid mirror."))
        }
        return result
    }

    static func load(from root: URL) throws -> Self {
        let file = root.appendingPathComponent("settings.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file)).validated()
    }

    func save(to root: URL) throws -> Self {
        let value = try validated()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(value).write(to: root.appendingPathComponent("settings.json"), options: .atomic)
        return value
    }
}
