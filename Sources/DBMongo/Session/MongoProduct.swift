import DBCore
import DBLanguage

/// Which of the servers and services that speak this protocol is the one of a session.
enum MongoProduct: String, Sendable, Hashable {
    case mongodb = "MongoDB"
    case atlas = "MongoDB Atlas"
    /// Also the strings of Online Archive. It reads files and clusters with the language of MongoDB, and has no collections of its own.
    case dataFederation = "Atlas Data Federation"
    case documentDB = "Amazon DocumentDB"
    case azureDocumentDB = "Azure DocumentDB"
    case cosmosDB = "Azure Cosmos DB"
    case firestore = "Firestore"
    case ferretDB = "FerretDB"

    /// https://www.mongodb.com/docs/atlas/data-federation/supported-unsupported/diagnostic-commands/ says how to know Data Federation.
    init(buildInfo: MongoDocument, host: String) {
        let host = host.lowercased()
        func isOf(_ domains: String...) -> Bool { domains.contains { host.hasSuffix($0) } }
        self = if buildInfo["dataLake"] != nil || Self.isFederated(host: host) {
            .dataFederation
        } else if Self.ferretVersion(buildInfo) != nil {
            .ferretDB
        } else if isOf(".docdb.amazonaws.com", ".docdb-elastic.amazonaws.com", ".docdb.amazonaws.com.cn") {
            .documentDB
        } else if isOf(".mongocluster.cosmos.azure.com") {
            .azureDocumentDB
        } else if isOf(".mongo.cosmos.azure.com", ".documents.azure.com") {
            .cosmosDB
        } else if isOf(".firestore.goog") {
            .firestore
        } else if isOf(".mongodb.net") {
            .atlas
        } else {
            .mongodb
        }
    }

    static func isFederated(host: String) -> Bool { host.lowercased().hasSuffix(".query.mongodb.net") }

    private static func ferretVersion(_ buildInfo: MongoDocument) -> String? {
        buildInfo["ferretdb"]?.documentValue?["version"]?.stringValue ?? buildInfo["ferretdbVersion"]?.stringValue
    }

    func information(_ buildInfo: MongoDocument) -> ServerInfo {
        // The version of the others says which MongoDB they imitate, and these two say their own apart.
        let own = switch self {
        case .ferretDB: Self.ferretVersion(buildInfo)
        case .dataFederation: buildInfo["dataLake"]?.documentValue?["version"]?.stringValue
        default: String?.none
        }
        return ServerInfo(product: rawValue, version: own ?? buildInfo["version"]?.stringValue ?? "unknown")
    }

    /// Its version says what it can do.
    var isGenuine: Bool { self == .mongodb || self == .atlas }

    /// It bills what each query reads, so the app reads nothing that nobody asked for: no counts and no samples (ATL-3). In these services a
    /// count reads too: https://www.mongodb.com/docs/atlas/billing/data-federation/
    var chargesForReading: Bool { self == .dataFederation || self == .firestore }
}
