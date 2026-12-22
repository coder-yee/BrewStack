import Foundation

extension Brew {
    func processEnvironment(forBrew: Bool, inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = inherited
        env["PATH"] = "\(prefix.path)/bin:\(prefix.path)/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["LC_ALL"] = "en_US.UTF-8"
        guard forBrew else { return env }
        // Never opt the app's brew subprocesses into cloning the core tap.
        env.removeValue(forKey: "HOMEBREW_NO_INSTALL_FROM_API")
        for key in ["HOMEBREW_NO_ENV_HINTS", "HOMEBREW_NO_INSTALL_CLEANUP", "HOMEBREW_NO_AUTO_UPDATE",
                    "HOMEBREW_NO_INSTALL_UPGRADE", "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK"] {
            env[key] = "1"
        }
        return network.environment(env)
    }

    // Brew checks this list when installing transitive dependencies as well.
    // Restrict only the mutating child process, so a preview can still report conflicts.
    func protectedEnvironment(_ environment: [String: String]) throws -> [String: String] {
        var result = environment
        let key = "HOMEBREW_FORBIDDEN_FORMULAE"
        var existing = Set((result[key] ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
        for folder in ["Cellar", "opt"] {
            let path = prefix.appendingPathComponent(folder).path
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let entries = try FileManager.default.contentsOfDirectory(atPath: path)
            existing.formUnion(entries.filter { !$0.hasPrefix(".") && !$0.contains(where: \.isWhitespace) })
        }
        if !existing.isEmpty { result[key] = existing.sorted().joined(separator: " ") }
        return result
    }
}
