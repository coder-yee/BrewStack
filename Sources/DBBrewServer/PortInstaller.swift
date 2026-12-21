import BrewCore
import CryptoKit
import Darwin
import Foundation
import Security

/// macOS handles the authorization. The app never receives an administrator password.
enum PortInstaller {
    static let label = PortAccess.label
    static let path = "/Library/PrivilegedHelperTools/" + label
    static let plist = "/Library/LaunchDaemons/" + label + ".plist"
    static var installed: Bool {
        FileManager.default.fileExists(atPath: path) || FileManager.default.fileExists(atPath: plist)
    }

    static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func signature() throws -> String {
        var code: SecCode?
        var info: CFDictionary?
        var executable: SecStaticCode?
        let flags = SecCSFlags(rawValue: 0)
        guard SecCodeCopySelf(flags, &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, flags, nil) == errSecSuccess,
              SecCodeCopyStaticCode(code, flags, &executable) == errSecSuccess, let executable,
              SecCodeCopySigningInformation(executable, flags, &info) == errSecSuccess,
              let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data, hash.count == 20
        else { throw Problem(tr("无法验证应用签名。", "Could not verify the app signature.")) }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    static func command(remove: Bool) throws -> Command {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/" + label)
        let expected = Bundle.main.object(forInfoDictionaryKey: "DBBrewPortHelperSHA256") as? String
        let bytes = remove ? Data() : try Data(contentsOf: helper)
        return try plan(remove: remove, uid: getuid(), signature: signature(), helper: bytes, expected: expected)
    }

    static func plan(remove: Bool, uid: uid_t, signature: String, helper: Data, expected: String?) throws -> Command {
        guard uid >= 501 && uid <= Int32.max, signature.wholeMatch(of: #/[a-f0-9]{40}/#) != nil,
              remove || (!helper.isEmpty && helper.count < 300_000 && digest(helper) == expected) else {
            throw Problem(tr("站点助手校验失败，请使用完整的应用包。", "Site helper verification failed. Use the complete app bundle."))
        }
        let action = remove ? "remove" : "install"
        let literal = program.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        // Supply fixed-format arguments and verified bytes, never a user-writable executable path.
        let script = """
        on run argv
            set bodyText to "\(literal)"
            set cmd to "/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C /bin/sh -c " & quoted form of bodyText
            set cmd to cmd & " DBBrew \(action) \(uid) \(signature) \(digest(helper)) " & quoted form of (item 1 of argv)
            do shell script cmd with administrator privileges
        end run
        """
        return Command(URL(fileURLWithPath: "/usr/bin/osascript"), ["-e", script, helper.base64EncodedString()])
    }

    static func run(remove: Bool) async throws {
        let command = try command(remove: remove)
        let task = Process()
        task.executableURL = command.executable
        task.arguments = command.arguments
        task.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        task.standardError = pipe
        try task.run()
        let output = await Task.detached {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }.value
        if task.terminationStatus != 0 {
            if output.contains("(-128)") { throw CancellationError() }
            if output.contains("DBBrew: owner") {
                throw Problem(tr("站点助手已由其他账户授权。", "Another account owns the site helper."))
            }
            throw Problem(tr("站点助手操作失败，请检查后台项目和管理员授权。",
                             "Site helper operation failed. Check background items and administrator approval.")
                          + "\n" + String(output.prefix(240)))
        }
    }

    static let program = #"""
    set -eu
    umask 077
    action=$1
    owner=$2
    signature=$3
    sha=$4
    label=\#(label)
    tools=/Library/PrivilegedHelperTools
    jobs=/Library/LaunchDaemons
    helper=$tools/$label
    plist=$jobs/$label.plist
    fail() { echo "DBBrew: $1" >&2; exit 1; }
    safe() {
        [ ! -L "$1" ] && [ "$(/usr/bin/stat -f %u "$1")" = 0 ] || fail unsafe
        mode=$(/usr/bin/stat -f %Lp "$1")
        [ "$((0$mode & 0022))" = 0 ] || fail writable
    }
    check() {
        result=$(/usr/bin/openssl dgst -sha256 -r "$1" | /usr/bin/cut -d' ' -f1)
        [ -n "$result" ] && [ "$result" = "$2" ] || fail digest
    }
    field() { /usr/bin/plutil -extract "$1" raw "$plist"; }
    safe /Library
    if [ "$action" = install ] && [ ! -e "$tools" ] && [ ! -L "$tools" ]; then
        /bin/mkdir -m 755 "$tools"
    fi
    for dir in "$tools" "$jobs"; do
        [ -d "$dir" ] || fail directory
        safe "$dir"
    done
    [ ! -L "$helper" ] && [ ! -L "$plist" ] || fail link
    old=0
    if [ -e "$helper" ] || [ -e "$plist" ]; then
        [ -f "$helper" ] && [ -f "$plist" ] || fail incomplete
        safe "$helper"
        safe "$plist"
        [ "$(field Label)" = "$label" ] && [ "$(field ProgramArguments.0)" = "$helper" ] || fail conflict
        [ "$(field ProgramArguments.1)" = "$owner" ] || fail owner
        check "$helper" "$(field DBBrewSHA256)"
        old=1
    fi
    loaded=0
    if /bin/launchctl print "system/$label" >/dev/null 2>&1; then
        [ "$old" = 1 ] || fail conflict
        loaded=1
    fi
    stage=$(/usr/bin/mktemp -d "$tools/.dbbrew.XXXXXXXX")
    changed=0
    finish() {
        status=$?
        trap - EXIT
        if [ "$status" != 0 ] && [ "$changed" = 1 ]; then
            /bin/rm -f "$plist" "$helper"
            if [ "$old" = 1 ]; then
                /bin/mv "$stage/old-tool" "$helper"
                /bin/mv "$stage/old-job" "$plist"
                if [ "$loaded" = 1 ]; then /bin/launchctl bootstrap system "$plist"; fi
            fi
        fi
        /bin/rm -f "$stage/job" "$stage/tool" "$stage/old-job" "$stage/old-tool"
        /bin/rmdir "$stage"
        exit "$status"
    }
    trap finish EXIT
    if [ "$action" = install ]; then
        printf '%s' "$5" | /usr/bin/openssl base64 -d -A > "$stage/tool"
        check "$stage/tool" "$sha"
        /usr/bin/codesign --verify --strict "$stage/tool"
        /bin/cat > "$stage/job" <<EOF
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict>
      <key>Label</key><string>$label</string>
      <key>ProgramArguments</key><array><string>$helper</string><string>$owner</string><string>$signature</string></array>
      <key>MachServices</key><dict><key>$label</key><true/></dict>
      <key>AssociatedBundleIdentifiers</key><array><string>com.coderyee.DBBrewServer</string></array>
      <key>DBBrewSHA256</key><string>$sha</string>
    </dict></plist>
    EOF
        /usr/bin/plutil -lint "$stage/job" >/dev/null
        /usr/sbin/chown root:wheel "$stage/tool" "$stage/job"
        /bin/chmod 755 "$stage/tool"
        /bin/chmod 644 "$stage/job"
    elif [ "$action" != remove ] || [ "$old" != 1 ]; then
        fail missing
    fi
    if [ "$old" = 1 ]; then
        /bin/cp -p "$helper" "$stage/old-tool"
        /bin/cp -p "$plist" "$stage/old-job"
    fi
    if [ "$loaded" = 1 ]; then /bin/launchctl bootout "system/$label"; fi
    changed=1
    if [ "$action" = remove ]; then
        /bin/rm "$plist" "$helper"
    else
        /bin/mv -f "$stage/tool" "$helper"
        /bin/mv -f "$stage/job" "$plist"
        /bin/launchctl bootstrap system "$plist"
    fi
    """#
}
