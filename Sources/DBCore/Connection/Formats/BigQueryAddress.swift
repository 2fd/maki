import Foundation

/// The addresses of BigQuery (BQ-1): SQLAlchemy, the JDBC and ODBC drivers, and the profiles of dbt. Whatever server they name, the app only
/// talks to the ones of Google.
struct BigQueryAddress {
    private var project: String?
    private var dataset: String?
    private var location: String?
    private var billingProject: String?
    private var file: GoogleKeyFile?
    private var impersonatedAccount: String?
    /// The text names credentials that the user has to give.
    private var needsCredentials: String?
    private var bytes: String?
    private var notes: [String] = []

    private static let otherServer = DBError.unsupported("The text sends the queries to another server. The app only talks to BigQuery at Google, so emulators are not supported.")
    private static let choosesFile = "The text names a key file, which is not opened by itself. Drop the file, or paste what it has inside."

    // MARK: bigquery://

    static func parse(_ match: ConnectionStringLocator.URIMatch) throws -> ParsedConnection {
        let body = match.bodies[0]
        // The JDBC driver writes the address of Google where the project goes, and settings after it.
        if body.contains(";") || body.starts(with: "http".unicodeScalars) && body.contains(":") { return try parseJDBC(match.rest) }
        let end = body.firstIndex { "/?#".unicodeScalars.contains($0) } ?? body.endIndex
        var address = BigQueryAddress()
        var parameters = ConnectionParameters(query: (body[end...].firstIndex(of: "?").map { body[($0 + 1)...] } ?? []).prefix { $0 != "#" })
        address.project = PercentEncoding.decode(body[..<end]).text
        address.dataset = body[end...].prefix { $0 != "?" && $0 != "#" }.split(separator: "/").first.map { PercentEncoding.decode($0).text }

        if parameters.contains("apiendpoint", "endpoint") { throw otherServer }
        address.location = parameters.take("location")
        address.billingProject = parameters.take("billingprojectid", "billingproject", "executionproject")
        address.bytes = parameters.take("maximumbytesbilled")
        address.impersonatedAccount = parameters.take("impersonateserviceaccount", "targetprincipal")
        let quota = parameters.take("quotaprojectid")
        // Without a value, it is what this app writes when it leaves the key out.
        let namesKey = parameters.contains("credentialsbase64", "credentialsinfo")
        if let text = parameters.take("credentialsbase64") {
            try address.readKey(PastedJSON.object(base64: text))
        } else if let text = parameters.take("credentialsinfo") {
            try address.readKey(PastedJSON.object(text))
        } else if namesKey {
            address.needsCredentials = "The text does not have the key of the service account. Drop its file, or paste what it has inside."
        } else if parameters.take("credentialspath") != nil {
            address.needsCredentials = choosesFile
        }
        if let quota = GoogleKeyFile.project(quota) {
            address.file = address.file ?? (address.needsCredentials == nil ? GoogleKeyFile(credentials: GoogleCredentials(source: .authorizedUser)) : nil)
            address.file?.credentials.quotaProject = quota
        }
        // Some of them make a query write its result in a table. None is used.
        _ = parameters.takeAll(["credentialsbase64", "credentialsinfo", "credentialspath"])
        if !parameters.remaining.isEmpty { address.notes.append("Only the project, the dataset, the location, the limit of bytes and the credentials are used. The other parameters were ignored.") }
        return try address.connection()
    }

    private mutating func readKey(_ object: [String: Any]?) throws {
        guard let object, let key = try GoogleKeyFile.parse(object) else {
            throw DBError.syntax(message: "The credentials in the text are not a key of Google. Copy them again.", position: nil)
        }
        file = key
    }

    // MARK: JDBC and ODBC

    /// `Driver=…BigQuery…;Catalog=project;OAuthMechanism=0;KeyFilePath=…`
    static func readSettings(_ text: PastedText) throws -> ParsedConnection? {
        guard text.text.lowercased().contains("bigquery") else { return nil }
        for line in text.lines where line.count <= 16_384 {
            let settings = SemicolonSettings.parse(ConnectionStringLocator.unwrap(line).first == "{" ? line : unquoted(line))
            if settings["driver"]?.lowercased().contains("bigquery") == true { return try connection(settings) }
        }
        return try readProfile(text)
    }

    private static func unquoted(_ line: Scalars) -> Scalars { line.first == "\"" && line.last == "\"" && line.count > 1 ? line.dropFirst().dropLast() : line }

    private static func parseJDBC(_ rest: Scalars) throws -> ParsedConnection {
        let end = rest.firstIndex(of: ";") ?? rest.endIndex
        let server = String(rest[..<end]).lowercased().replacing("https://", with: "")
        let host = server.prefix { !":/".contains($0) }
        guard host.isEmpty || host == "googleapis.com" || host.hasSuffix(".googleapis.com") else { throw otherServer }
        var settings = rest[end...].dropFirst()
        while let last = settings.last, "\"'`".unicodeScalars.contains(last) { settings.removeLast() }
        return try connection(SemicolonSettings.parse(settings))
    }

    private static func connection(_ settings: [String: String]) throws -> ParsedConnection {
        func value(_ names: String...) -> String? { names.lazy.compactMap { settings[$0] }.first { !$0.isEmpty } }
        if value("endpointoverrides", "privateserviceconnecturis", "rooturl") != nil { throw otherServer }
        if let universe = value("universedomain"), universe != "googleapis.com" { throw otherServer }
        var address = BigQueryAddress()
        address.project = value("projectid", "catalog", "project")
        address.dataset = value("defaultdataset", "dataset")
        address.location = value("location")
        address.bytes = value("maximumbytesbilled")
        address.impersonatedAccount = value("serviceaccountimpersonationemail")
        switch value("oauthtype", "oauthmechanism") ?? "3" {
        case "0": try address.readServiceAccount(key: value("oauthpvtkey", "keyfile"), path: value("oauthpvtkeypath", "keyfilepath", "oauthpvtkeyfilepath"))
        case "3": break
        case "1": address.needsCredentials = "The login with the browser is not supported. Run “\(GoogleCredentials.loginCommand)”, and choose the login of gcloud."
        case "2": address.needsCredentials = "The text has a token of one user, which was not kept. Choose the key of a service account or the login of gcloud."
        default: throw DBError.unsupported("The login with a company account (workforce or workload identity) is not supported yet. Use a service account.")
        }
        return try address.connection()
    }

    private mutating func readServiceAccount(key: String?, path: String?) throws {
        if let key, let object = PastedJSON.object(key) { return try readKey(object) }
        guard (path ?? key)?.lowercased().hasSuffix(".p12") != true else {
            needsCredentials = "Keys in P12 format are not supported. Create one in JSON format for the same service account, and drop it here."
            return
        }
        needsCredentials = Self.choosesFile
    }

    // MARK: dbt

    /// A target of `profiles.yml`: the lines next to `type: bigquery`.
    private static func readProfile(_ text: PastedText) throws -> ParsedConnection? {
        let lines = text.text.split(whereSeparator: \.isNewline)
        guard let type = lines.firstIndex(where: { setting($0).map { $0.key == "type" && $0.value == "bigquery" } == true }) else { return nil }
        let depth = lines[type].prefix { $0 == " " }.count
        func isNear(_ line: Substring) -> Bool { line.prefix { $0 == " " }.count >= depth }
        let start = lines[..<type].lastIndex { !isNear($0) }.map { $0 + 1 } ?? 0, end = lines[type...].firstIndex { !isNear($0) } ?? lines.endIndex
        let pairs = lines[start..<end].filter { $0.prefix { $0 == " " }.count == depth }.compactMap(setting)
        let settings = Dictionary(pairs.map { ($0.key, $0.value) }) { _, last in last }
        if settings["api_endpoint"] != nil { throw otherServer }

        var address = BigQueryAddress()
        address.project = settings["project"] ?? settings["database"]
        address.dataset = settings["dataset"] ?? settings["schema"]
        address.location = settings["location"]
        address.billingProject = settings["execution_project"]
        address.bytes = settings["maximum_bytes_billed"]
        address.impersonatedAccount = settings["impersonate_service_account"]
        switch settings["method"] {
        case nil, "oauth": break
        case "service-account": try address.readServiceAccount(key: nil, path: settings["keyfile"])
        case "service-account-json": address.needsCredentials = "The key is not taken from a profile. Drop its file, or paste what it has inside."
        default: address.needsCredentials = "The login of the profile is not supported. Choose the key of a service account or the login of gcloud."
        }
        return try address.connection()
    }

    private static func setting(_ line: Substring) -> (key: String, value: String)? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let value = line[line.index(after: colon)...].prefix { $0 != "#" }
        return (line[..<colon].trimmingCharacters(in: .whitespaces), value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t")))
    }

    // MARK: Variables

    static func readVariables(_ text: PastedText) throws -> ParsedConnection? {
        let variables = text.variables
        if variables.has(endingIn: "BIGQUERY_EMULATOR_HOST") { throw otherServer }
        guard let project = variables.value(endingIn: "BIGQUERY_PROJECT", "BIGQUERY_PROJECT_ID", "BQ_PROJECT", "BQ_PROJECT_ID") else { return nil }
        var address = BigQueryAddress()
        address.project = project
        address.dataset = variables.value(endingIn: "BIGQUERY_DATASET", "BIGQUERY_DATASET_ID", "BQ_DATASET", "BQ_DATASET_ID")
        address.location = variables.value(endingIn: "BIGQUERY_LOCATION", "BQ_LOCATION")
        if variables["GOOGLE_APPLICATION_CREDENTIALS"] != nil { address.needsCredentials = choosesFile }
        return try address.connection()
    }

    // MARK: Connection

    private func connection() throws -> ParsedConnection {
        var draft = ServiceDraft(.bigQuery(BigQueryProject(project: "")))
        draft.notes = notes
        var place = BigQueryProject(project: "")
        if let project, !project.isEmpty, !Placeholder.isWhole(project.scalars) {
            if let name = GoogleKeyFile.project(project) { place.project = name } else { draft.notes.append("The ID of the project is not valid. It has only letters, digits and dashes.") }
        }
        place.project = place.project.isEmpty ? file?.project ?? "" : place.project
        if place.project.isEmpty {
            draft.missing.insert(.project)
            draft.notes.append("The text does not say the project. Type it.")
        }
        // Simba also takes `project.dataset`.
        if let name = dataset?.split(separator: ".").last.map(String.init), !Placeholder.isWhole(name.scalars) {
            let isValid = name.utf8.count <= 1024 && name.unicodeScalars.allSatisfy { $0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "_" || $0 == "-" }
            if isValid { place.dataset = name } else { draft.notes.append("The name of the dataset is not valid, so it was ignored.") }
        }
        if let location, !location.isEmpty {
            if GoogleKeyFile.isName(location) { place.location = location } else { draft.notes.append("The location is not valid, so it was ignored.") }
        }
        if let billing = GoogleKeyFile.project(billingProject), billing != place.project { place.billingProject = billing }
        draft.service = .bigQuery(place)
        try addLogin(to: &draft)
        addLimit(to: &draft)
        (draft.name, draft.hints) = (place.dataset ?? (place.project.isEmpty ? nil : place.project), [place.project])
        return try draft.finish()
    }

    private func addLogin(to draft: inout ServiceDraft) throws {
        if let needsCredentials {
            draft.missing.insert(.googleCredentials)
            draft.notes.append(needsCredentials)
            return
        }
        var credentials = file?.credentials ?? GoogleCredentials(source: .authorizedUser)
        draft.notes += file?.notes ?? []
        if credentials.source == .authorizedUser, file?.notes.isEmpty != false { draft.notes.append(GoogleKeyFile.usesLogin) }
        if let impersonatedAccount {
            guard GoogleKeyFile.isServiceAccount(impersonatedAccount) else {
                throw DBError.syntax(message: "The account to impersonate is not the email of a service account.", position: nil)
            }
            credentials.impersonatedAccount = impersonatedAccount
        }
        draft.authentication = .google(credentials)
    }

    /// A text can only lower what a query costs at most. To raise it, the user has to say so (BQ-3).
    private func addLimit(to draft: inout ServiceDraft) {
        guard let bytes, let limit = Int64(bytes), limit > 0 else { return }
        if limit <= QueryLimits.defaultBytesPerQuery {
            if limit < QueryLimits.defaultBytesPerQuery { draft.limits = QueryLimits(bytesPerQuery: limit) }
        } else {
            draft.notes.append("The text allows queries that read more than 1 GiB. The limit was not raised: change it in the connection if you need to.")
        }
    }
}
