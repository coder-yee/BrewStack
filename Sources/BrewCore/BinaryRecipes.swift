import Foundation

extension Brew {
    /// Intel distributions and source builds verified against the respective taps.
    /// A version pin or qualified tap keeps its own requested installation path.
    func binaryRecipe(for name: String, info: Data) throws -> LocalRecipe? {
        #if arch(x86_64)
        switch name {
        case "mysql", "mariadb":
            guard let recipe = SQLServerSource.recipe(for: name, info: info),
                  hasSQLBuildTools(for: name) else { return nil }
            return recipe
        case "mongodb-community":
            // mongodb/homebrew-brew, a717bead235bc52057e0c385f21af23707ecc350.
            // No post_install, service registration, shell or database-tools dependencies.
            let needsLLVM = Self.mongoNeedsLLVM
            if needsLLVM {
                guard let llvm = library("llvm", series: nil, files: ["lib/c++/libc++.1.dylib",
                    "lib/c++/libc++abi.1.dylib", "lib/unwind/libunwind.1.dylib"]),
                      llvm.path == prefix.appendingPathComponent("opt/llvm").resolvingSymlinksInPath().path else {
                    throw Problem(tr("MongoDB 9.0.9 需要 macOS 15，旧系统需要已安装的 Homebrew LLVM 运行库。",
                                     "MongoDB 9.0.9 requires macOS 15 or an existing Homebrew LLVM runtime on older systems."))
                }
            }
            let relocation = needsLLVM ? """
                runtime = HOMEBREW_PREFIX/"opt/llvm/lib/c++/libc++.1.dylib"
                system "/usr/bin/install_name_tool", "-change", "/usr/lib/libc++.1.dylib", runtime, bin/"mongod"
                system "/usr/bin/codesign", "-f", "-s", "-", bin/"mongod"
                system bin/"mongod", "--version"
            """ : ""
            return LocalRecipe(package: name, name: "dbbrew-\(needsLLVM ? "llvm-" : "")mongodb-community@9.0.9", version: "9.0.9", ruby: """
            class Dbbrew\(needsLLVM ? "Llvm" : "")MongodbCommunityAT909 < Formula
              homepage "https://www.mongodb.com/"
              url "https://fastdl.mongodb.org/osx/mongodb-macos-x86_64-9.0.9.tgz"
              version "9.0.9"
              sha256 "de77f5502b2b723cc05214af525024f4f965a3637083d34da8f8b2af7b111fb7"
              keg_only "for DB Brew Server's local services"

              def install
                bin.install "bin/mongod"
            \(relocation)
                doc.install Dir["LICENSE*", "THIRD-PARTY-NOTICES*", "MPL*"]
              end
            end

            """)
        default: return nil
        }
        #else
        return nil
        #endif
    }

    #if arch(x86_64)
    // The Ruby builds use opt paths. Check that each is already linked to the
    // validated keg, without creating links or upgrading a missing dependency.
    private func hasSQLBuildTools(for name: String) -> Bool {
        func linked(_ rack: String, _ files: [String], series: String? = nil) -> Bool {
            guard let keg = library(rack, series: series, files: files),
                  keg.path == prefix.appendingPathComponent("opt/\(rack)").resolvingSymlinksInPath().path else { return false }
            return files.filter { $0.hasPrefix("bin/") }.allSatisfy {
                FileManager.default.isExecutableFile(atPath: keg.appendingPathComponent($0).path)
            }
        }
        guard linked("cmake", ["bin/cmake"]), linked("ninja", ["bin/ninja"]),
              linked("pkgconf", ["bin/pkg-config"]),
              linked("openssl@3", ["include/openssl/ssl.h", "lib/libssl.dylib", "lib/libcrypto.dylib"], series: "3")
        else { return false }
        if name == "mariadb" { return linked("fmt", ["include/fmt/args.h"]) }
        return linked("llvm", ["bin/clang", "bin/clang++", "include/c++/v1/string",
                               "lib/c++/libc++.dylib", "lib/unwind/libunwind.dylib"])
    }
    #endif
}

#if arch(x86_64)
// The current server releases lack macOS Intel bottles. Keep the SQL clients
// and initialization scripts in the same keg, but leave initialization to DB Brew.
private enum SQLServerSource {
    private struct Metadata: Decodable {
        struct Entry: Decodable {
            struct Versions: Decodable { let stable: String? }
            struct URLs: Decodable {
                struct Source: Decodable { let url, checksum: String? }
                let stable: Source?
            }
            let name: String
            let fullName, tap: String?
            let disabled: Bool?
            let versions: Versions?
            let urls: URLs?
        }
        let formulae: [Entry]
    }

    static func recipe(for name: String, info: Data) -> LocalRecipe? {
        let maria = name == "mariadb"
        let version = maria ? "13.1.2" : "26.10.0.1"
        let url = maria
            ? "https://archive.mariadb.org/mariadb-\(version)/source/mariadb-\(version).tar.gz"
            : "https://cdn.mysql.com/Downloads/MySQL-26.10/mysql-\(version).tar.gz"
        let sha = maria
            ? "097bf3b7692ebbe8106a854af4ada1f4ecb0759c93ebd946b536fe9ef78eaa7a"
            : "3d91f6b127ffd2fbd04794c1a11a364a4c73f89c8c44d1e2a07f5661a1b7a46a"
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let entries = try? decoder.decode(Metadata.self, from: info).formulae.filter({ $0.name == name }),
              entries.count == 1, let entry = entries.first,
              entry.tap == "homebrew/core", entry.disabled == false,
              entry.fullName == name || entry.fullName == "homebrew/core/\(name)",
              entry.versions?.stable == version, entry.urls?.stable?.url == url,
              entry.urls?.stable?.checksum?.lowercased() == sha else { return nil }

        let suffix = version.replacingOccurrences(of: ".", with: "")
        let ruby = #"""
        class Dbbrew\#(name.capitalized)AT\#(suffix) < Formula
          homepage "\#(maria ? "https://mariadb.org/" : "https://dev.mysql.com/")"
          url "\#(url)"
          version "\#(version)"
          sha256 "\#(sha)"
          keg_only "for DB Brew Server's local services"

          unless (HOMEBREW_PREFIX/"opt/bison/bin/bison").executable?
            resource "bison" do
              url "https://ftp.gnu.org/gnu/bison/bison-3.8.2.tar.xz"
              sha256 "9bba0214ccf7f1079c5d59210045227bcf619519840ebfa80cd3849cff5a5bf2"
            end
          end
        \#(maria ? pcreResource : "")

          def install
            opt = HOMEBREW_PREFIX/"opt"
            cmake = (opt/"cmake/bin/cmake").to_s
            ninja = opt/"ninja/bin/ninja"
            %w[cmake ninja pkgconf m4].each { |tool| ENV.prepend_path "PATH", opt/tool/"bin" }
            bison = opt/"bison/bin/bison"
            unless bison.executable?
              tools = buildpath/"parser-tools"
              resource("bison").stage do
                system "./configure", "--prefix=#{tools}", "--disable-nls", "--disable-dependency-tracking", "M4=m4"
                system "make", "install"
              end
              bison = tools/"bin/bison"
            end
            ssl = opt/"openssl@3"
            ENV.prepend_path "PKG_CONFIG_PATH", ssl/"lib/pkgconfig"
            ENV.prepend_path "HOMEBREW_INCLUDE_PATHS", ssl/"include"
            ENV.prepend_path "HOMEBREW_LIBRARY_PATHS", ssl/"lib"
            args = %W[
              -DCMAKE_MAKE_PROGRAM=#{ninja}
              -DCMAKE_POLICY_VERSION_MINIMUM=3.5
              -DBISON_EXECUTABLE=#{bison}
              -DOPENSSL_ROOT_DIR=#{ssl}
              -DWITH_SSL=system
              -DWITH_UNIT_TESTS=OFF
              -DWITH_ZLIB=bundled
              -DINSTALL_BINDIR=bin
              -DINSTALL_SBINDIR=bin
              -DINSTALL_MYSQLSHAREDIR=share/mysql
              -DINSTALL_PLUGINDIR=lib/plugin
              -DINSTALL_SYSCONFDIR=#{prefix}/etc
              -DSYSCONFDIR=#{prefix}/etc
              -DMYSQL_DATADIR=#{prefix}/var/mysql
            ]
            args << "-DCMAKE_C_FLAGS_RELEASE=-O1 -DNDEBUG"
            args << "-DCMAKE_CXX_FLAGS_RELEASE=-O1 -DNDEBUG"
        \#(maria ? mariaOptions : mysqlOptions)
            system cmake, "-G", "Ninja", "-S", ".", "-B", "_build", *std_cmake_args, *args
            system cmake, "--build", "_build", "--parallel", "4"
            system cmake, "--install", "_build"
        \#(maria ? "    bin.install_symlink prefix/\"scripts/mariadb-install-db\"" : "")
            %w[\#(maria ? "mariadbd mariadb mariadb-install-db" : "mysqld mysql")].each do |program|
              odie "Missing #{program} in #{bin}" unless (bin/program).executable?
            end
          end
        end

        """#
        return LocalRecipe(package: name, name: "dbbrew-\(name)@\(version)", version: version, ruby: ruby)
    }

    // Let Brew verify the source before the sandboxed build. MariaDB's bundled
    // mode tries to fetch PCRE2 from inside the CMake build.
    private static let pcreResource = #"""
      unless (HOMEBREW_PREFIX/"opt/pcre2/include/pcre2.h").file?
        resource "pcre2" do
          url "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.49/pcre2-10.49.tar.bz2"
          sha256 "53c156e1ba416a20da8e65395daa132da0d80e76910424caca3fcdae7831d384"
        end
      end
    """#

    private static let mariaOptions = #"""
        pcre = opt/"pcre2"
        unless (pcre/"include/pcre2.h").file?
          pcre = buildpath/"private-pcre"
          resource("pcre2").stage do
            system cmake, "-G", "Ninja", "-S", ".", "-B", "build", "-DCMAKE_MAKE_PROGRAM=#{ninja}",
                   "-DCMAKE_INSTALL_PREFIX=#{pcre}", "-DCMAKE_INSTALL_LIBDIR=lib", "-DCMAKE_BUILD_TYPE=Release",
                   "-DPCRE2_BUILD_TESTS=OFF", "-DPCRE2_BUILD_PCRE2GREP=OFF", "-DBUILD_SHARED_LIBS=OFF",
                   "-DCMAKE_POSITION_INDEPENDENT_CODE=ON"
            system cmake, "--build", "build", "--parallel", "4", "--target", "install"
          end
        end
        ENV.prepend_path "PKG_CONFIG_PATH", pcre/"lib/pkgconfig"
        ENV.prepend_path "HOMEBREW_LIBRARY_PATHS", pcre/"lib"
        ENV.prepend_path "HOMEBREW_INCLUDE_PATHS", pcre/"include"
        ENV.prepend_path "HOMEBREW_INCLUDE_PATHS", opt/"fmt/include"
        args += %W[
          -DCMAKE_PREFIX_PATH=#{pcre};#{opt}/fmt;#{ssl}
          -DPCRE2_INCLUDE_DIR=#{pcre}/include
          -DWITH_PCRE=system
          -DLIBFMT_INCLUDE_DIR=#{opt}/fmt/include
          -DWITH_LIBFMT=system
          -DWITH_SUBMODULE_UPDATE=OFF
          -DWITH_SBOM=OFF
          -DWITH_WSREP=OFF
          -DWITH_EMBEDDED_SERVER=OFF
          -DPLUGIN_MROONGA=NO
          -DPLUGIN_ROCKSDB=NO
          -DPLUGIN_SPIDER=NO
          -DPLUGIN_CONNECT=NO
          -DCONNECT_WITH_JDBC=OFF
          -DDEFAULT_CHARSET=utf8mb4
          -DDEFAULT_COLLATION=utf8mb4_general_ci
        ]
    """#

    private static let mysqlOptions = #"""
        # Darwin declares suseconds_t in sys/time.h. The health monitor
        # otherwise relies on incidental transitive includes from libc++.
        inreplace "components/health_monitor/health_monitor_util.cc",
                  "#include <chrono>", "#include <sys/time.h>\n#include <chrono>"
        # Adapt the homebrew/core InnoDB traits fix for LLVM's current libc++.
        headers = "storage/innobase/include"
        inreplace "#{headers}/log0parsed_index_lru_cache.h" do |s|
          s.gsub! "basic_string<byte>", "basic_string<byte, my_char_traits<byte>>"
          s.gsub! "basic_string_view<byte>", "basic_string_view<byte, my_char_traits<byte>>"
        end
        inreplace "#{headers}/ut0prefix_cache.h" do |s|
          s.gsub! '#include "univ.i"', "#include \"my_char_traits.h\"\n#include \"univ.i\""
          s.gsub! "basic_string<CharType>", "basic_string<CharType, my_char_traits<CharType>>"
          s.gsub! "basic_string_view<CharType>", "basic_string_view<CharType, my_char_traits<CharType>>"
          s.gsub! "std::char_traits<CharType>::compare", "my_char_traits<CharType>::compare"
        end
        llvm = opt/"llvm"
        args += %W[
          -DCMAKE_C_COMPILER=#{llvm}/bin/clang
          -DCMAKE_CXX_COMPILER=#{llvm}/bin/clang++
          -DWITH_AUTHENTICATION_WEBAUTHN=OFF
          -DWITH_MYSQL_SERVER_TELEMETRY=OFF
          -DWITH_MYSQL_CLIENT_TELEMETRY=OFF
          -DWITH_EDITLINE=system
          -DWITH_ROUTER=OFF
          -DWITH_LTO=OFF
          -DWITH_SYSTEM_LIBS=OFF
        ]
        # LLVM 22+ no longer includes the declarations for std::nothrow and
        # std::is_trivial_v transitively in every MySQL translation unit.
        args << "-DCMAKE_CXX_FLAGS=-nostdinc++ -isystem #{llvm}/include/c++/v1 -include type_traits -include new"
        flags = "-L#{llvm}/lib/c++ -L#{llvm}/lib/unwind -Wl,-rpath,#{llvm}/lib/c++ -Wl,-rpath,#{llvm}/lib/unwind -lunwind"
        %w[EXE SHARED MODULE].each { |type| args << "-DCMAKE_#{type}_LINKER_FLAGS=#{flags}" }
    """#
}
#endif
