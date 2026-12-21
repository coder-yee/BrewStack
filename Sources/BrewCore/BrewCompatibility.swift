import Foundation

public enum BrewCompatibility {
    /// First client release that understands manifest_sha256 in bottle blocks.
    public static let minimum = "7.0.14"

    private typealias Release = (Int, Int, Int)

    private static func release(_ text: String) -> Release? {
        let pattern = #/(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)/#
        guard let match = text.wholeMatch(of: pattern),
              let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3) else { return nil }
        return (major, minor, patch)
    }

    public static func version(in output: String) -> String? {
        let firstLine = output.prefix { !$0.isNewline }
        guard let match = firstLine.wholeMatch(of: #/Homebrew ([0-9.]+)(?:-[0-9]+-g[0-9a-f]+)?/#) else { return nil }
        let version = String(match.1)
        return release(version) == nil ? nil : version
    }

    public static func supports(_ version: String) -> Bool {
        guard let candidate = release(version), let required = release(minimum) else { return false }
        return candidate >= required
    }

    public static func issue(in output: String) -> Problem? {
        let failure = #"\bundefined[ \t]+method[ \t]+[\x60'"]?manifest_sha256[\x60'"]?[ \t]+for[ \t]+(?:an instance of |#<)?BottleSpecification\b"#
        guard output.range(of: failure, options: .regularExpression) != nil else { return nil }
        return Problem(tr("当前 Homebrew 无法识别 manifest_sha256。此配方需要 Homebrew \(minimum) 或更高版本。",
                          "This Homebrew client cannot read manifest_sha256. This formula requires Homebrew \(minimum) or later."))
    }
}
