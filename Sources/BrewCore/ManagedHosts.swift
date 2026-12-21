import Darwin
import Foundation

/// Compiled into both the app and the system helper. XPC carries canonical DNS
/// names only. The helper constructs all addresses and revalidates the file.
enum ManagedHosts {
    enum Failure: Error {
        case invalidName, malformed, conflict(String), unsafe, changed, system(Int32)
        var code: Int32 {
            switch self {
            case .invalidName: return EINVAL
            case .malformed: return EILSEQ
            case .conflict: return EEXIST
            case .unsafe: return EACCES
            case .changed: return EAGAIN
            case .system(let value): return value
            }
        }
    }

    static let limit = 65_536

    static func validHost(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return host.utf8.count <= 253 && host.lowercased() != "localhost"
            && labels.last?.contains(where: { $0.isLetter }) == true
            && labels.allSatisfy { label in
                (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                    && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }
    }

    static func payload(_ names: [String]) throws -> Data {
        guard names.allSatisfy(validHost) else { throw Failure.invalidName }
        let body = Data(Set(names.map { $0.lowercased() }).sorted().joined(separator: "\n").utf8)
        guard body.count <= limit else { throw Failure.invalidName }
        return body
    }

    static func updated(_ original: Data, payload: Data) throws -> Data {
        guard payload.count <= limit, let body = String(data: payload, encoding: .ascii) else {
            throw Failure.invalidName
        }
        let entries = body.isEmpty ? [] : body.components(separatedBy: "\n")
        guard try self.payload(entries) == payload else { throw Failure.invalidName }
        let names = Set(entries)
        guard let existing = String(data: original, encoding: .utf8), original.elementsEqual(existing.utf8) else {
            throw Failure.malformed
        }
        let marker = "db-brew-server:hosts"
        let begin = "# BEGIN \(marker)", end = "# END \(marker)"
        let invalid = Failure.malformed
        func record(_ host: String) -> String { "127.0.0.1\t\(host) # \(marker)" }

        // Retain the original line endings and bytes of every unmanaged line.
        var lines = (existing as NSString).components(separatedBy: "\n")
        var start: Int?, finish: Int?
        var managed = Set<String>()
        for (i, raw) in lines.enumerated() {
            guard !raw.hasSuffix("\r") || i < lines.count - 1 else { throw invalid }
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            guard !line.contains("\r"), !line.contains("\0") else { throw invalid }
            if line == begin {
                guard start == nil else { throw invalid }
                start = i
            } else if line == end {
                guard start != nil, finish == nil else { throw invalid }
                finish = i
            } else if start != nil && finish == nil {
                let parts = line.split(whereSeparator: \.isWhitespace)
                guard parts.count == 4 else { throw invalid }
                let host = String(parts[1])
                guard validHost(host), host == host.lowercased(), line == record(host), managed.insert(host).inserted else { throw invalid }
            } else {
                guard !line.contains(marker) else { throw invalid }
                let fields = line.prefix(while: { $0 != "#" }).split(whereSeparator: \.isWhitespace)
                for alias in fields.dropFirst() {
                    let name = alias.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    guard !names.contains(name) else {
                        throw Failure.conflict(name)
                    }
                }
            }
        }
        let cr = existing.contains("\r\n") ? "\r" : ""
        let block = names.isEmpty ? [] : ([begin] + names.sorted().map(record) + [end]).map { $0 + cr }
        if let start {
            guard let finish else { throw invalid }
            lines.replaceSubrange(start...finish, with: block)
        } else if !block.isEmpty {
            // Insert before an unterminated file to preserve its final line exactly.
            lines.insert(contentsOf: block, at: lines.last == "" ? lines.count - 1 : 0)
        }
        return Data(lines.joined(separator: "\n").utf8)
    }

    // Called with one constant path in the helper. Independent temporary files
    // are used by the tests. Never follow links or replace a concurrently edited file.
    @discardableResult
    static func update(file: String, payload: Data, owner: uid_t) throws -> Bool {
        let fd = open(file, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.system(errno) }
        defer { close(fd) }
        var source = stat()
        guard fstat(fd, &source) == 0, source.st_mode & S_IFMT == S_IFREG,
              source.st_uid == owner, source.st_mode & 0o022 == 0, source.st_nlink == 1,
              source.st_size >= 0, source.st_size <= 4_194_304 else { throw Failure.unsafe }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.changed }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let original = try input.read(upToCount: Int(source.st_size) + 1) ?? Data()
        guard original.count == source.st_size else { throw Failure.changed }
        let result = try updated(original, payload: payload)
        guard result != original else { return false }

        var pattern = (file + ".dbbrew.XXXXXXXX").utf8CString
        let output = pattern.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard output >= 0 else { throw Failure.system(errno) }
        let stage = String(cString: Array(pattern))
        var committed = false
        defer {
            close(output)
            if !committed { unlink(stage) }
        }
        guard fcopyfile(fd, output, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
            throw Failure.system(errno)
        }
        let target = FileHandle(fileDescriptor: output, closeOnDealloc: false)
        try target.write(contentsOf: result)
        var staged = stat()
        guard fsync(output) == 0, fstat(output, &staged) == 0, staged.st_size == result.count,
              staged.st_uid == source.st_uid, staged.st_gid == source.st_gid,
              staged.st_mode == source.st_mode else { throw Failure.unsafe }

        try input.seek(toOffset: 0)
        var latest = stat()
        guard try input.read(upToCount: original.count + 1) ?? Data() == original,
              lstat(file, &latest) == 0, latest.st_dev == source.st_dev, latest.st_ino == source.st_ino,
              latest.st_ctimespec.tv_sec == source.st_ctimespec.tv_sec,
              latest.st_ctimespec.tv_nsec == source.st_ctimespec.tv_nsec else { throw Failure.changed }
        guard rename(stage, file) == 0 else { throw Failure.system(errno) }
        committed = true
        return true
    }
}
