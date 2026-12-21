import Foundation

/// Directives are rebuilt inside location /, never appended as a raw Nginx
/// configuration. Only internal redirects may hand a request to PHP.
public struct SiteRules {
    public let indexes: [String]
    let directives: [String]

    public static func defaultIndex(php: Bool) -> String {
        php ? "index.php index.html index.htm" : "index.html index.htm"
    }

    public static func fallback(for site: Site) -> String {
        let php = !site.php.isEmpty
        let entry = site.indexFiles.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = (entry.isEmpty ? defaultIndex(php: php) : entry)
            .split { $0.isWhitespace || $0 == "," || $0 == "，" }
        let first = php ? names.first(where: { $0.hasSuffix(".php") }) : nil
        return "try_files $uri $uri/ " + (first.map { "/\($0)?$query_string" } ?? "=404") + ";"
    }

    public init(_ site: Site) throws {
        let php = !site.php.isEmpty
        let custom = site.indexFiles.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = (custom.isEmpty ? Self.defaultIndex(php: php) : custom)
            .split { $0.isWhitespace || $0 == "," || $0 == "，" }.map(String.init)
        guard !names.isEmpty, names.count <= 32,
              names.allSatisfy({ name in
                  name.utf8.count <= 255 && name.wholeMatch(of: #/[A-Za-z0-9_-][A-Za-z0-9_.-]*/#) != nil &&
                  !name.contains("..")
              }) else {
            throw Problem(tr("默认首页请填写文件名，用空格分隔。", "Enter index filenames separated by spaces."))
        }
        if !php && names.contains(where: { $0.range(of: #"(?i)\.(php|pht|phar|inc)"#, options: .regularExpression) != nil }) {
            throw Problem(tr("PHP 首页需要将站点类型设为 PHP。", "Choose a PHP site to use a PHP index file."))
        }
        indexes = names
        guard site.rewriteRules.utf8.count <= 32_768 else {
            throw Problem(tr("伪静态规则过长。", "Rewrite rules are too long."))
        }
        var rules = [String]()
        var hasFallback = false
        let source = site.rewriteRules.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = source.components(separatedBy: .newlines).enumerated().filter {
            let line = $0.element.trimmingCharacters(in: .whitespaces)
            return !line.isEmpty && !line.hasPrefix("#")
        }
        // Accept a pasted root location wrapper, but never emit user-defined blocks.
        if let first = lines.first, first.element.split(whereSeparator: \.isWhitespace) == ["location", "/", "{"],
           lines.last?.element.trimmingCharacters(in: .whitespaces) == "}" {
            lines.removeFirst()
            lines.removeLast()
        }
        for (offset, raw) in lines {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.last == ";" { line.removeLast() }
            let invalid = Problem(tr("伪静态规则第 \(offset + 1) 行无效。请使用 rewrite … last; 或 try_files。",
                                     "Invalid rule on line \(offset + 1). Use rewrite … last; or try_files."))
            guard !hasFallback, line.utf8.count <= 4096,
                  !line.unicodeScalars.contains(where: { $0.value < 32 && $0.value != 9 }),
                  !line.contains(";"), !line.contains("#") else { throw invalid }
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            switch words.first {
            case "rewrite":
                guard words.count == 3 || (words.count == 4 && words[3] == "last"),
                      Self.internalURI(words[2]) else { throw invalid }
                var pattern = words[1]
                if pattern.count >= 2, pattern.first == pattern.last, pattern.first == "\"" || pattern.first == "'" {
                    pattern = String(pattern.dropFirst().dropLast())
                }
                guard !pattern.isEmpty, !pattern.contains("\""), !pattern.contains("'"),
                      (try? NSRegularExpression(pattern: pattern)) != nil else { throw invalid }
                // Quote the PCRE so quantifier braces cannot delimit Nginx blocks.
                pattern = pattern.replacingOccurrences(of: "\\", with: "\\\\")
                rules.append("rewrite \"\(pattern)\" \(words[2]) last;")
            case "try_files":
                // Any earlier candidate may be served directly, without a new
                // location lookup. Never allow an arbitrary PHP file there.
                guard words.count >= 3, let target = words.last,
                      words.dropFirst().dropLast().allSatisfy({ $0 == "$uri" || $0 == "$uri/" }),
                      target == "=404" || Self.internalURI(target) else { throw invalid }
                rules.append(words.joined(separator: " ") + ";")
                hasFallback = true
            default: throw invalid
            }
        }
        if !hasFallback { rules.append(Self.fallback(for: site)) }
        directives = rules
    }

    private static func internalURI(_ value: String) -> Bool {
        guard value.hasPrefix("/"), !value.hasPrefix("//"), !value.contains(".."),
              value.wholeMatch(of: #/[-A-Za-z0-9_./?$&=+%:,~@]+/#) != nil else { return false }
        return true
    }

    var config: String {
        let body = directives.joined(separator: "\n        ")
        return """
        index \(indexes.joined(separator: " "));
        location / {
                \(body)
            }
        """
    }
}
