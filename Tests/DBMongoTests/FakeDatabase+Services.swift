import DBLanguage
import Foundation
@testable import DBMongo

extension FakeDatabase {
    /// What the services that speak this protocol do in another way than a server.
    struct Service: Sendable {
        /// Extra fields of `buildInfo`.
        var buildInfo: MongoDocument = ["gitVersion": "abc"]
        /// Behind a load balancer, which says it in every handshake.
        var serviceID: MongoObjectID?
        /// The subject of the certificate that can log in.
        var certificateSubject: String?
        /// The answer to `connectionStatus`, or an old server that does not know it.
        var authentication: MongoDocument?
        /// Free and Flex clusters of Atlas: https://www.mongodb.com/docs/atlas/reference/free-shared-limitations/
        var isSharedCluster = false
        /// The number of the connections that the operations of a shared cluster say, when it is not the one of the handshake.
        var proxiedConnection: Int32?
        /// https://www.mongodb.com/docs/atlas/data-federation/supported-unsupported/limitations/
        var isFederated = false

        func logsInWithCertificate(_ request: FakeServer.Request) -> Bool {
            let fields = Set(request.command.map(\.key))
            guard let certificateSubject, request.database == "$external", request.command["mechanism"] == "MONGODB-X509",
                  fields.isSubset(of: ["authenticate", "mechanism", "user", "$db"]) else { return false }
            return request.command["user"].map { $0 == .string(certificateSubject) } ?? true
        }
    }

    /// https://github.com/mongodb/specifications/blob/master/source/load-balancers/load-balancers.md
    func describeThroughLoadBalancer(_ reply: MongoDocument, _ request: FakeServer.Request) throws -> MongoDocument {
        guard request.command["loadBalanced"] == true, let serviceID = service.serviceID else { return reply }
        var reply = reply
        reply["serviceId"] = .objectID(serviceID)
        reply["logicalSessionTimeoutMinutes"] = nil
        return reply
    }

    func status(_ command: MongoDocument) throws -> MongoDocument {
        guard let authentication = service.authentication, command["showPrivileges"] == true else {
            throw Failure(code: 59, name: "CommandNotFound", message: "no such command: 'connectionStatus'")
        }
        return ["authInfo": .document(authentication), "ok": .double(1)]
    }

    // MARK: Operations

    /// `nil` for a server, which has the usual ones.
    func serviceOperations(_ stages: [MongoDocument]) throws -> [MongoDocument]? {
        if service.isSharedCluster {
            throw Failure(code: 8000, name: "AtlasError", message: "$currentOp is not allowed or the syntax is incorrect, see the Atlas documentation for more information")
        }
        guard service.isFederated else { return nil }
        guard stages == [["$currentOp": [:]]] else { throw Failure(code: 8000, name: "AtlasError", message: "unsupported pipeline") }
        // The question itself is there too, without an identifier, and so is the work of another program.
        return slowOperations.keys.sorted().map { number -> MongoDocument in
            let name = slowOperations[number].flatMap { applicationNames[$0.connection] } ?? ""
            return ["type": "op", "opid": .objectID(Self.identifier(number)), "clientMetadata": ["application": ["name": .string(name)]]]
        } + [["type": "op", "clientMetadata": ["application": ["name": "MongoDB Shell"]]],
             ["type": "op", "opid": .objectID(Self.identifier(77)), "clientMetadata": ["application": ["name": "MongoDB Shell"]]]]
    }

    /// The command, not the stage. The filters are not applied, as a careless proxy would do.
    func ownOperations(_ request: FakeServer.Request) throws -> MongoDocument {
        guard request.database == "admin", request.command["$ownOps"] == true else { throw Failure(code: 13, name: "Unauthorized", message: "not authorized") }
        let running = slowOperations.keys.sorted().map { number -> MongoDocument in
            let connection = slowOperations[number]?.connection ?? 0
            return ["opid": .int32(number), "connectionId": .int32(service.proxiedConnection ?? connectionID(connection)), "appName": .string(applicationNames[connection] ?? "")]
        }
        // Another program with the same user, whose connection has the same number in another server.
        let stranger: MongoDocument = ["opid": 4999, "connectionId": .int32(connectionID(0)), "appName": "billing"]
        return ["inprog": .array((running + [stranger]).map(MongoValue.document)), "ok": .double(1)]
    }

    private static func identifier(_ number: Int32) -> MongoObjectID { MongoObjectID(hex: String(format: "%024x", number)) ?? .generate() }

    func operationNumber(_ value: MongoValue?) -> Int32? {
        switch value {
        case .int32(let number): number
        case .objectID(let identifier): Int32(identifier.description, radix: 16)
        default: nil
        }
    }
}
