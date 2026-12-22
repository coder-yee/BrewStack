import Foundation

public struct Command: Sendable {
    public let executable: URL
    public let arguments: [String]
    let recipe: LocalRecipe?
    public let historicalFormula: String?
    public init(_ executable: URL, _ arguments: [String]) {
        self.init(executable, arguments, recipe: nil)
    }

    static func phpEnvironment(_ inherited: [String: String]) -> [String: String] {
        var env = inherited
        env["PHPRC"] = nil
        env["PHP_INI_SCAN_DIR"] = nil
        return env
    }

    /// Issuing a site certificate requires no NSS or package-manager probes.
    /// Keep the original PATH and trust-store selection for explicit -install.
    public func serviceEnvironment(_ inherited: [String: String]) -> [String: String] {
        if executable.lastPathComponent == "php-fpm", arguments.contains("-c") {
            return Self.phpEnvironment(inherited)
        }
        guard executable.lastPathComponent == "mkcert", arguments.contains("-cert-file"),
              !arguments.contains("-install") else { return inherited }
        var environment = inherited
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["TRUST_STORES"] = "system"
        environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        return environment
    }
    init(_ executable: URL, historicalFormula name: String) {
        self.executable = executable
        arguments = ["install", "--formula", "--skip-link", "dbbrew/versions/" + name]
        historicalFormula = name
        recipe = nil
    }

    init(_ executable: URL, _ arguments: [String], recipe: LocalRecipe?) {
        historicalFormula = nil
        self.executable = executable
        self.arguments = arguments
        self.recipe = recipe
    }
}

public struct LaunchPlan: Sendable {
    public let setup: [Command]
    public let run: Command
    public init(setup: [Command] = [], run: Command) {
        self.setup = setup
        self.run = run
    }
}

public struct Problem: LocalizedError, Sendable {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}
