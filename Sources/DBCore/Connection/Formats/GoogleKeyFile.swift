import Foundation

/// The JSON files with the credentials of Google: the key of a service account, and the login of `gcloud` (BQ-1). Their addresses are never
/// followed. The one of an impersonated account is only read for its email.
struct GoogleKeyFile {
    var credentials: GoogleCredentials
    /// Of the account, or the one that pays. The data can be in another one.
    var project: String?
    var notes: [String] = []

    static func read(_ text: PastedText) throws -> ParsedConnection? {
        // The driver of Java can have the file inside of its own settings.
        guard !text.text.lowercased().contains("bigquery://"), text.text.contains("\"type\"") || text.text.contains("\\\"type\\\"") || text.text.contains("client_secret"),
              let object = PastedJSON.object(in: text.text), let file = try GoogleKeyFile.parse(object) else { return nil }
        var draft = ServiceDraft(.bigQuery(BigQueryProject(project: file.project ?? "")))
        (draft.authentication, draft.notes) = (.google(file.credentials), file.notes)
        if let project = file.project {
            (draft.name, draft.hints) = (project, [project])
            draft.notes.append("The project is the one of the credentials. If the data is in another one, change it.")
        } else {
            draft.missing.insert(.project)
            draft.notes.append("The file does not say the project. Type it.")
        }
        return try draft.finish()
    }

    /// `nil` when it is another kind of JSON.
    static func parse(_ object: [String: Any]) throws -> GoogleKeyFile? {
        switch object["type"] as? String {
        case "service_account":
            return GoogleKeyFile(credentials: GoogleCredentials(source: .serviceAccount(try key(object))), project: project(object["project_id"]))
        case "authorized_user":
            let quota = project(object["quota_project_id"])
            return GoogleKeyFile(credentials: GoogleCredentials(source: .authorizedUser, quotaProject: quota), project: quota, notes: [usesLogin])
        case "impersonated_service_account":
            return try impersonation(object)
        case "external_account", "external_account_authorized_user":
            throw DBError.unsupported("This is the login of a company account (workforce or workload identity), which is not supported yet. Use a service account.")
        case "gdch_service_account":
            throw DBError.unsupported("This key is for Google Distributed Cloud, which is not supported.")
        default:
            guard object["installed"] != nil || object["web"] != nil, object.count == 1 else { return nil }
            throw DBError.unsupported("This file identifies an app, not a user. Use the key of a service account, or the login of gcloud.")
        }
    }

    static let usesLogin = "The login of gcloud on this Mac is used. It is read in each connection, and never stored."

    private static func impersonation(_ object: [String: Any]) throws -> GoogleKeyFile {
        let prefix = "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/", suffix = ":generateAccessToken"
        guard let url = object["service_account_impersonation_url"] as? String, url.hasPrefix(prefix), url.hasSuffix(suffix),
              case let email = String(url.dropFirst(prefix.count).dropLast(suffix.count)), isServiceAccount(email) else {
            throw DBError.syntax(message: "The file does not name a service account of Google in the way that gcloud writes it.", position: nil)
        }
        guard (object["delegates"] as? [Any] ?? []).isEmpty else {
            throw DBError.unsupported("The account is reached through other ones (delegates), which is not supported.")
        }
        guard let source = object["source_credentials"] as? [String: Any], source["type"] as? String != "impersonated_service_account",
              var file = try parse(source) else {
            throw DBError.syntax(message: "The file does not say who impersonates the service account.", position: nil)
        }
        file.credentials.impersonatedAccount = email
        // It is in the project of its email, which is a better guess than the one that pays.
        let domain = email.split(separator: "@").last?.split(separator: ".").map(String.init) ?? []
        let home = domain.count == 4 && domain[1] == "iam" ? domain[0] : nil
        file.project = project(object["quota_project_id"]) ?? project(home) ?? file.project
        return file
    }

    private static func key(_ object: [String: Any]) throws -> ServiceAccountKey {
        if let universe = object["universe_domain"] as? String, universe != "googleapis.com" {
            throw DBError.unsupported("The key is for another cloud, not for Google Cloud.")
        }
        guard let email = object["client_email"] as? String, isServiceAccount(email), let privateKey = object["private_key"] as? String,
              privateKey.contains("-----BEGIN PRIVATE KEY-----"), privateKey.contains("-----END PRIVATE KEY-----"), !privateKey.containsScalar("\0") else {
            throw DBError.syntax(message: "The key of the service account is not complete. Download it again, and paste the whole file.", position: nil)
        }
        let keyID = object["private_key_id"] as? String ?? ""
        return ServiceAccountKey(email: email, keyID: isName(keyID) ? keyID : "", privateKey: privateKey)
    }

    // MARK: Names

    /// It ends up in an address of Google, so nothing in it can change that address.
    static func isServiceAccount(_ email: String) -> Bool {
        let parts = email.split(separator: "@", omittingEmptySubsequences: false).map(String.init)
        return parts.count == 2 && parts.allSatisfy { isName($0) } && parts[1].hasSuffix(".gserviceaccount.com")
    }

    static func project(_ value: Any?) -> String? {
        // `example.com:project` is one of a domain.
        guard let text = value as? String, isName(text.replacing(":", with: ".")), text.utf8.count <= 100 else { return nil }
        return text
    }

    static func isName(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first, first.isASCIIAlphanumeric, text.utf8.count <= 320 else { return false }
        return text.unicodeScalars.allSatisfy { $0.isASCIIAlphanumeric || "-_.".unicodeScalars.contains($0) } && !text.contains("..")
    }
}
