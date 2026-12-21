import Darwin
import Foundation

// A small OP_MSG client for the admin commands used by MongoAccount. It
// accepts no URI, hostname, database, command text or user-supplied keys.
enum MongoBSON {
    static var invalid: Problem {
        Problem(tr("MongoDB 返回了无效的响应。", "Invalid MongoDB response."))
    }

    static func int(_ value: Int32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    static func document(_ fields: Data) -> Data {
        int(Int32(fields.count + 5)) + fields + Data([0])
    }

    private static func field(_ type: UInt8, _ key: String, _ bytes: Data) -> Data {
        Data([type]) + Data(key.utf8) + Data([0]) + bytes
    }

    static func string(_ key: String, _ value: String) -> Data {
        field(2, key, int(Int32(value.utf8.count + 1)) + Data(value.utf8) + Data([0]))
    }

    static func number(_ key: String, _ value: Int32 = 1) -> Data { field(16, key, int(value)) }
    static func yes(_ key: String) -> Data { field(8, key, Data([1])) }
    static func object(_ key: String, _ fields: Data) -> Data { field(3, key, document(fields)) }
    static func array(_ key: String, _ fields: Data) -> Data { field(4, key, document(fields)) }
    static func binary(_ key: String, _ bytes: Data) -> Data {
        field(5, key, int(Int32(bytes.count)) + Data([0]) + bytes)
    }

    struct Reader {
        let data: Data
        var offset = 0

        mutating func take(_ count: Int) throws -> Data {
            guard count >= 0, count <= data.count - offset else { throw invalid }
            defer { offset += count }
            return data.subdata(in: offset..<(offset + count))
        }

        mutating func i32() throws -> Int32 {
            try take(4).withUnsafeBytes { Int32(littleEndian: $0.loadUnaligned(as: Int32.self)) }
        }

        private mutating func key() throws -> String {
            guard let end = data[offset...].firstIndex(of: 0),
                  let value = String(data: data[offset..<end], encoding: .utf8) else { throw invalid }
            offset = end + 1
            return value
        }

        mutating func read(depth: Int = 0) throws -> [String: Value] {
            guard depth < 12, try i32() == data.count, data.count >= 5, data.last == 0 else { throw invalid }
            var result = [String: Value]()
            while offset < data.count - 1 {
                let type = try take(1)[0]
                let name = try key()
                guard result[name] == nil else { throw invalid }
                let value: Value
                switch type {
                case 1:
                    let bits = try take(8).withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
                    value = Double(bitPattern: bits) == 1 ? .number(1) : .other
                case 2:
                    let length = try i32()
                    let bytes = try take(Int(length))
                    guard bytes.last == 0, let text = String(data: bytes.dropLast(), encoding: .utf8) else { throw invalid }
                    value = .text(text)
                case 3, 4:
                    let length = try i32()
                    offset -= 4
                    var child = Reader(data: try take(Int(length)))
                    value = .object(try child.read(depth: depth + 1))
                case 5:
                    let length = try i32()
                    let subtype = try take(1)[0]
                    let bytes = try take(Int(length))
                    value = subtype == 0 ? .binary(bytes) : .other
                case 7: _ = try take(12); value = .other // ObjectId
                case 8:
                    let byte = try take(1)[0]
                    guard byte <= 1 else { throw invalid }
                    value = .flag(byte == 1)
                case 9, 17, 18: _ = try take(8); value = .other // datetime, timestamp, int64
                case 10: value = .other
                case 16: value = .number(try i32())
                default: throw invalid
                }
                result[name] = value
            }
            guard offset == data.count - 1 else { throw invalid }
            return result
        }
    }

    enum Value {
        case text(String), number(Int32), flag(Bool), binary(Data), object([String: Value]), other
    }
}

final class MongoAdminConnection {
    private let socketFD: Int32
    private var request: Int32 = 0

    private static var disconnected: Problem {
        Problem(tr("无法连接本机 MongoDB，或连接已中断。", "The local MongoDB connection failed or was interrupted."))
    }

    init(port: Int) throws {
        guard let number = UInt16(exactly: port), number != 0 else { throw Self.disconnected }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.disconnected }
        var timeout = timeval(tv_sec: 8, tv_usec: 0), yes: Int32 = 1
        let size = socklen_t(MemoryLayout<timeval>.size)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_port = number.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let length = socklen_t(addr.sin_len)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0,
              withUnsafePointer(to: &addr, { pointer in
                  pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
              }) == 0 else {
            close(fd)
            throw Self.disconnected
        }
        socketFD = fd
    }

    deinit { close(socketFD) }

    private func receive(_ length: Int) throws -> Data {
        guard (1...131072).contains(length) else { throw MongoBSON.invalid }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        var bytes = Data(count: length)
        try bytes.withUnsafeMutableBytes { pointer in
            var offset = 0
            while offset < length {
                let count = recv(socketFD, pointer.baseAddress!.advanced(by: offset), length - offset, 0)
                guard count > 0, ContinuousClock.now < deadline else { throw Self.disconnected }
                offset += count
            }
        }
        return bytes
    }

    // Deliberately never return MongoDB's errmsg, which can quote a command.
    struct Rejected: Error { let code: Int32 }

    @discardableResult func command(_ fields: Data) throws -> [String: MongoBSON.Value] {
        request += 1
        let body = Data(repeating: 0, count: 5) + MongoBSON.document(fields + MongoBSON.string("$db", "admin"))
        var message = Data()
        for n in [Int32(body.count + 16), request, 0, 2013] { message.append(MongoBSON.int(n)) }
        message.append(body)
        try message.withUnsafeBytes { pointer in
            var offset = 0
            while offset < pointer.count {
                let count = send(socketFD, pointer.baseAddress!.advanced(by: offset), pointer.count - offset, 0)
                guard count > 0 else { throw Self.disconnected }
                offset += count
            }
        }
        var header = MongoBSON.Reader(data: try receive(16))
        let length = try header.i32()
        _ = try header.i32()
        guard try header.i32() == request, try header.i32() == 2013 else { throw MongoBSON.invalid }
        var bodyReader = MongoBSON.Reader(data: try receive(Int(length) - 16))
        guard try bodyReader.take(5) == Data(repeating: 0, count: 5) else { throw MongoBSON.invalid }
        var document = MongoBSON.Reader(data: try bodyReader.take(bodyReader.data.count - 5))
        let response = try document.read()
        guard case .number(1) = response["ok"], response["writeConcernError"] == nil else {
            if case .number(let code) = response["code"] { throw Rejected(code: code) }
            throw MongoBSON.invalid
        }
        return response
    }
}
