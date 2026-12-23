import Foundation

extension LocalRecipe {
    // A failed download leaves a formula in our managed tap without a keg.
    // Only accept an exact match to a previous DB Brew template, including the
    // checksum, flags and paths. Never interpret or execute the old Ruby file.
    func matchesPreviousPHPRecipe(_ existing: Data) -> Bool {
        guard package == "php", PHPRelease.valid(version), name == "dbbrew-php@" + version else { return false }
        func indented(_ value: String, spaces: Int) -> String {
            value.replacingOccurrences(of: "\n", with: "\n" + String(repeating: " ", count: spaces))
        }
        let main = indented(PHPRelease.sourceURLBlock(version: version), spaces: 2)
        let dependency = indented(PHPRelease.onigURLBlock, spaces: 4)
        // Reconstruct the exact pre-0.1.26 template, including non-xz URLs.
        let old = ruby.replacingOccurrences(of: """
                   "--enable-shmop", "--enable-sysvsem", "--enable-sysvshm", "--enable-sysvmsg",
                   "--enable-calendar", "--enable-ftp", "--enable-soap", "--with-bz2=#{sdk}/usr",

        """, with: "")
        if old != ruby, existing.elementsEqual(old.utf8) { return true }
        guard old.contains(main) else { return false }
        let previous = old
            .replacingOccurrences(of: main, with: indented(PreviousMirrors.sourceURLBlock(version: version), spaces: 2))
            .replacingOccurrences(of: dependency, with: indented(PreviousMirrors.onigURLBlock, spaces: 4))
        if existing.elementsEqual(previous.utf8) { return true }
        let original = old
            .replacingOccurrences(of: main, with: "url \"https://www.php.net/distributions/php-\(version).tar.xz\"")
            .replacingOccurrences(of: dependency, with: "url \"https://github.com/kkos/oniguruma/releases/download/v6.9.10/onig-6.9.10.tar.gz\"")
        return existing.elementsEqual(original.utf8)
    }
}

private enum PreviousMirrors {
    static func sourceURLBlock(version: String) -> String {
        let series = version.split(separator: ".").prefix(2).joined()
        let file = "php-\(version).tar.xz"
        return mirrors(path: "macports/distfiles/php\(series)/\(file)", official: "https://www.php.net/distributions/\(file)")
    }

    static let onigURLBlock = mirrors(path: "gentoo/distfiles/b1/onig-6.9.10.tar.gz",
                                      official: "https://sources.buildroot.net/oniguruma/onig-6.9.10.tar.gz")

    private static func mirrors(path: String, official: String) -> String {
        let tuna = "https://mirrors.tuna.tsinghua.edu.cn/\(path)"
        let nju = "https://mirrors.nju.edu.cn/\(path)"
        let ustc = "https://mirrors.ustc.edu.cn/\(path)"
        return """
        case ENV["HOMEBREW_BOTTLE_DOMAIN"]
        when "https://mirrors.ustc.edu.cn/homebrew-bottles"
          url "\(ustc)"
          mirror "\(tuna)"
          mirror "\(nju)"
          mirror "\(official)"
        when "https://mirrors.tuna.tsinghua.edu.cn/homebrew-bottles"
          url "\(tuna)"
          mirror "\(nju)"
          mirror "\(official)"
        else
          url "\(official)"
          mirror "\(tuna)"
          mirror "\(nju)"
        end
        """
    }
}
