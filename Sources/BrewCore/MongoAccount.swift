import CommonCrypto
import CryptoKit
import Foundation

/// Account administration for a single app-owned standalone mongod. All
/// account operations require --auth. Only creating the first administrator
/// uses MongoDB's documented localhost exception.
public enum MongoAccount {
    private typealias B = MongoBSON

    public static func verify(port: Int, username: String, password: String) async throws {
        try await perform {
            _ = try administrator(port, username, password)
        }
    }

    public static func change(port: Int, currentUser: String?, currentPassword: String,
                              username: String, password: String) async throws {
        try await perform {
            try validate(username, password)
            if let currentUser {
                let connection = try administrator(port, currentUser, currentPassword)
                if currentUser == username {
                    try connection.command(B.string("updateUser", username) + B.string("pwd", password))
                    do {
                        _ = try administrator(port, username, password)
                    } catch {
                        // Retain the authenticated session until the committed
                        // password is known to work on a new connection.
                        try connection.command(B.string("updateUser", username) + B.string("pwd", currentPassword))
                        throw error
                    }
                    return
                }
                // createUser fails rather than overwriting any existing account.
                try create(connection, username, password)
                do {
                    let verified = try administrator(port, username, password)
                    try verified.command(B.string("dropUser", currentUser))
                } catch {
                    // If the response to dropUser was lost, never drop the
                    // new administrator unless the old one still works.
                    if let old = try? administrator(port, currentUser, currentPassword) {
                        _ = try? old.command(B.string("dropUser", username))
                    }
                    throw error
                }
            } else {
                let connection = try securedConnection(port)
                try create(connection, username, password)
                _ = try administrator(port, username, password)
            }
        }
    }

    private static func perform(_ work: @escaping @Sendable () throws -> Void) async throws {
        try Task.checkCancellation()
        // Don't block the main actor on the socket, or cancel halfway through
        // creating and verifying the replacement administrator.
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do { try work(); reply.resume() }
                catch let rejected as MongoAdminConnection.Rejected {
                    let message: String
                    switch rejected.code {
                    case 18: message = tr("MongoDB 当前账户或密码错误。", "Incorrect current MongoDB username or password.")
                    case 13: message = tr("MongoDB 已有用户或授权不足，请核对管理员设置。",
                                          "MongoDB already has users or insufficient permissions. Check the administrator settings.")
                    case 51003, 11000: message = tr("该 MongoDB 账户已存在。", "This MongoDB username is already in use.")
                    default: message = tr("MongoDB 拒绝了账户操作（\(rejected.code)）。",
                                          "MongoDB rejected the account operation (\(rejected.code)).")
                    }
                    reply.resume(throwing: Problem(message))
                } catch { reply.resume(throwing: error) }
            }
        }
    }

    private static func validate(_ username: String, _ password: String) throws {
        guard username.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9_-]{0,31}/#) != nil,
              (1...128).contains(password.utf8.count), password.rangeOfCharacter(from: .controlCharacters) == nil,
              !normalized(password).isEmpty else {
            throw Problem(tr("请检查 MongoDB 账户名和密码。", "Check the MongoDB username and password."))
        }
    }

    private static func securedConnection(_ port: Int) throws -> MongoAdminConnection {
        // Do not send a password to a server whose admin database is open.
        let connection = try MongoAdminConnection(port: port)
        do {
            try connection.command(B.string("usersInfo", "dbbrew-auth-check"))
        } catch let rejected as MongoAdminConnection.Rejected where rejected.code == 13 {
            return connection
        }
        throw Problem(tr("请先启用 MongoDB 身份验证。", "Enable MongoDB authentication first."))
    }

    private static func create(_ connection: MongoAdminConnection, _ username: String, _ password: String) throws {
        let role = B.object("0", B.string("role", "root") + B.string("db", "admin"))
        let account = B.string("createUser", username) + B.string("pwd", password)
        let options = B.array("roles", role) + B.array("mechanisms", B.string("0", "SCRAM-SHA-256"))
        try connection.command(account + options + B.object("customData", B.yes("dbBrewManaged")))
    }

    private static func administrator(_ port: Int, _ username: String, _ password: String) throws -> MongoAdminConnection {
        try validate(username, password)
        let connection = try securedConnection(port)
        try authenticate(connection, username, password)
        let info = try connection.command(B.string("usersInfo", username))
        guard case .object(let users) = info["users"], case .object(let account) = users["0"],
              case .text(username) = account["user"], case .text("admin") = account["db"],
              case .object(let data) = account["customData"], case .flag(true) = data["dbBrewManaged"],
              case .object(let roles) = account["roles"], roles.values.contains(where: { value in
                  guard case .object(let role) = value, case .text("root") = role["role"],
                        case .text("admin") = role["db"] else { return false }
                  return true
              }) else {
            throw Problem(tr("只能管理由本应用创建的 MongoDB 管理员。", "Only administrators created by this app can be managed."))
        }
        return connection
    }

    // SASLprep B.1/C.1.2 mapping and NFKC for supported passwords. MongoDB
    // checks prohibited and unassigned characters when creating credentials.
    private static func normalized(_ password: String) -> String {
        var text = ""
        for scalar in password.unicodeScalars {
            switch scalar.value {
            case 0x00ad, 0x034f, 0x1806, 0x180b...0x180d, 0x200b...0x200d, 0x2060, 0xfe00...0xfe0f, 0xfeff: continue
            case 0x00a0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x3000: text.append(" ")
            default: text.unicodeScalars.append(scalar)
            }
        }
        return text.precomposedStringWithCompatibilityMapping
    }

    private static func authenticate(_ connection: MongoAdminConnection, _ username: String, _ password: String) throws {
        // SCRAM-SHA-256, RFC 7677. Check the server proof, including when
        // MongoDB 4.0/4.2 needs the final empty exchange.
        let nonce = Data((0..<24).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let first = "n=\(username),r=\(nonce)"
        let start = B.number("saslStart") + B.string("mechanism", "SCRAM-SHA-256")
        let challenge = try connection.command(start + B.binary("payload", Data(("n,," + first).utf8)) +
                                               B.object("options", B.yes("skipEmptyExchange")))
        guard case .number(let conversation) = challenge["conversationId"],
              case .flag(false) = challenge["done"], case .binary(let payload) = challenge["payload"],
              payload.count <= 4096, let server = String(data: payload, encoding: .ascii) else { throw B.invalid }
        let parts = server.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].hasPrefix("r="), parts[1].hasPrefix("s="), parts[2].hasPrefix("i="),
              let salt = Data(base64Encoded: String(parts[1].dropFirst(2))), (8...1024).contains(salt.count),
              let rounds = UInt32(parts[2].dropFirst(2)), (4096...1_000_000).contains(rounds) else { throw B.invalid }
        let combined = String(parts[0].dropFirst(2))
        guard combined.hasPrefix(nonce), combined.count > nonce.count else { throw B.invalid }
        let last = "c=biws,r=\(combined)"
        let transcript = Data("\(first),\(server),\(last)".utf8)
        let secret = normalized(password)
        var salted = Data(count: 32)
        let result = secret.withCString { passwordBytes in
            salt.withUnsafeBytes { saltBytes in
                salted.withUnsafeMutableBytes { output in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passwordBytes, secret.utf8.count,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds, output.bindMemory(to: UInt8.self).baseAddress, 32)
                }
            }
        }
        guard result == kCCSuccess else { throw B.invalid }
        let key = SymmetricKey(data: salted)
        let client = HMAC<SHA256>.authenticationCode(for: Data("Client Key".utf8), using: key)
        let stored = SymmetricKey(data: SHA256.hash(data: Data(client)))
        let signature = HMAC<SHA256>.authenticationCode(for: transcript, using: stored)
        let proof = Data(zip(client, signature).map { $0 ^ $1 }).base64EncodedString()
        let more = B.number("saslContinue") + B.number("conversationId", conversation)
        let reply = try connection.command(more + B.binary("payload", Data("\(last),p=\(proof)".utf8)))
        let serverKey = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: Data("Server Key".utf8), using: key))
        guard case .number(conversation) = reply["conversationId"], case .binary(let verifier) = reply["payload"],
              verifier.starts(with: [118, 61]), let mac = Data(base64Encoded: verifier.dropFirst(2)),
              HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: transcript, using: serverKey),
              case .flag(let done) = reply["done"] else { throw B.invalid }
        if !done {
            let finish = try connection.command(more + B.binary("payload", Data()))
            guard case .flag(true) = finish["done"], case .number(conversation) = finish["conversationId"],
                  case .binary(let empty) = finish["payload"], empty.isEmpty else { throw B.invalid }
        }
    }
}
