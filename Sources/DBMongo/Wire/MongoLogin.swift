import CryptoKit
import DBCore
import DBLanguage
import DBNet
import Foundation

/// SCRAM through `saslStart` and `saslContinue`: https://github.com/mongodb/specifications/blob/master/source/auth/auth.md
struct MongoLogin: Sendable {
    /// Servers finish in two or three steps.
    private static let maximumSteps = 5

    let username: String
    let source: String
    let mechanism: SCRAMClient.Mechanism
    /// Only tests pass one.
    var nonce = SCRAMClient.randomNonce()

    static let tooMuchWork = DBError.connection("The server has too much work, and refused the login. Try again in a moment.")

    static func mechanism(offered: [String]?) -> SCRAMClient.Mechanism {
        offered?.contains(SCRAMClient.Mechanism.sha256.rawValue) == true ? .sha256 : .sha1
    }

    func run(on socket: MongoSocket, password: String) async throws {
        guard !username.utf8.contains(0), !password.utf8.contains(0) else {
            throw DBError.authentication("The user and the password cannot contain null characters.")
        }
        var client = SCRAMClient(mechanism, username: username, password: mechanism == .sha1 ? digest(password) : password, nonce: nonce)
        var command: MongoDocument = [
            "saslStart": 1, "mechanism": .string(mechanism.rawValue), "payload": .binary(client.clientFirstMessage(), subtype: 0),
            "options": ["skipEmptyExchange": true],
        ]
        for step in 1...Self.maximumSteps {
            let reply: MongoDocument
            do {
                reply = try await socket.run(command, database: source)
            } catch let failure as ServerFailure {
                throw explain(failure)
            }
            guard case .binary(let payload, _) = reply["payload"], let conversation = reply["conversationId"] else {
                throw DBError.protocolViolation("The server sent a malformed login message.")
            }
            var answer = Data()
            switch step {
            case 1: answer = try client.clientFinalMessage(serverFirst: payload)
            case 2: try client.verify(serverFinal: payload)
            // Old servers want one more empty message.
            default: break
            }
            if reply["done"] == .bool(true) {
                guard client.isServerVerified else { throw DBError.authentication("The server ended the login before proving its identity.") }
                return
            }
            command = ["saslContinue": 1, "conversationId": conversation, "payload": .binary(answer, subtype: 0)]
        }
        throw DBError.protocolViolation("The server did not finish the login.")
    }

    /// SCRAM-SHA-1 takes the password hash of the first versions of MongoDB.
    private func digest(_ password: String) -> String {
        Insecure.MD5.hash(data: Data("\(username):mongo:\(password)".utf8)).map { byte in
            (byte < 16 ? "0" : "") + String(byte, radix: 16)
        }.joined()
    }

    /// Never quotes the server: its message could repeat what was sent (CON-9).
    private func explain(_ failure: ServerFailure) -> DBError {
        if failure.isOverload { return Self.tooMuchWork }
        return switch failure.error.code {
        // Atlas answers a wrong user or password with its own code.
        case "AuthenticationFailed", "UserNotFound", "AtlasError", "18", "11", "8000":
            .authentication("The server rejected the user or the password. The user was looked up in the database “\(source)” (authSource).")
        case "MechanismUnavailable", "334":
            .authentication("The user cannot log in with \(mechanism.rawValue).")
        case let code:
            .authentication("The login failed\(code.map { " (\($0))" } ?? "").")
        }
    }
}
