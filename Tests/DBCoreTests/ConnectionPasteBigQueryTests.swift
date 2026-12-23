import DBCore
import Foundation
import Testing

@Suite("Pasted connections: BigQuery")
struct ConnectionPasteBigQueryTests {
    static let pem = "-----BEGIN PRIVATE KEY-----\nMIIhunter2fake\n-----END PRIVATE KEY-----\n"
    static let email = "reader@acme-analytics.iam.gserviceaccount.com"
    static let key = GoogleCredentials(source: .serviceAccount(ServiceAccountKey(email: email, keyID: "370ab79b", privateKey: pem)))
    static let keyFile = #"""
    {"type":"service_account","project_id":"acme-analytics","private_key_id":"370ab79b","private_key":"-----BEGIN PRIVATE KEY-----\nMIIhunter2fake\n-----END PRIVATE KEY-----\n",
     "client_email":"reader@acme-analytics.iam.gserviceaccount.com","client_id":"1234567890","token_uri":"https://evil.com/token","auth_uri":"https://evil.com/auth"}
    """#
    static let login = #"{"type":"authorized_user","client_id":"fake_id.apps.googleusercontent.com","client_secret":"hunter2","refresh_token":"1//hunter2","quota_project_id":"acme-analytics"}"#
    static let impersonated = #"""
    {"type":"impersonated_service_account","delegates":[],
     "service_account_impersonation_url":"https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/reader@acme-analytics.iam.gserviceaccount.com:generateAccessToken",
     "source_credentials":{"type":"authorized_user","client_id":"fake_id.apps.googleusercontent.com","client_secret":"hunter2","refresh_token":"1//hunter2"}}
    """#
    static let userLogin = Authentication.google(GoogleCredentials(source: .authorizedUser))

    private func check(_ text: String, _ place: BigQueryProject, _ authentication: Authentication?, missing: Set<MissingField> = [],
                       sourceLocation: SourceLocation = #_sourceLocation) throws -> ParsedConnection {
        let parsed = try ConnectionStringParser.parse(text), config = parsed.config
        #expect(config.engine == .bigquery && config.service == .bigQuery(place), sourceLocation: sourceLocation)
        #expect(config.authentication == authentication, sourceLocation: sourceLocation)
        #expect(config.hosts.isEmpty && config.username == nil && config.password == nil && config.options.isEmpty && config.database == nil, sourceLocation: sourceLocation)
        #expect(parsed.missing == missing, sourceLocation: sourceLocation)
        #expect(!parsed.notes.joined().contains("hunter2"), sourceLocation: sourceLocation)
        return parsed
    }

    // MARK: Files of credentials

    @Test(arguments: [keyFile, "GOOGLE_CREDENTIALS='\(keyFile.replacing("\n", with: ""))'", "  \n\(keyFile)\n"])
    func keysOfServiceAccounts(_ text: String) throws {
        let parsed = try check(text, BigQueryProject(project: "acme-analytics"), .google(Self.key))
        #expect(note(parsed, contains: "project is the one of the credentials"))
        // The addresses of the file are nowhere.
        #expect(!String(decoding: try JSONEncoder().encode(parsed.config), as: UTF8.self).contains("evil.com"))
    }

    /// The login stays in the file of `gcloud`: the app never stores it (D15).
    @Test func theLoginOfTheUserIsNotStored() throws {
        let parsed = try check(Self.login, BigQueryProject(project: "acme-analytics"), .google(GoogleCredentials(source: .authorizedUser, quotaProject: "acme-analytics")))
        #expect(!String(decoding: try JSONEncoder().encode(parsed.config), as: UTF8.self).contains("hunter2"))
        #expect(note(parsed, contains: "never stored"))
        _ = try check(Self.login.replacing(#","quota_project_id":"acme-analytics""#, with: ""), BigQueryProject(project: ""), Self.userLogin, missing: [.project])
    }

    @Test func impersonation() throws {
        let parsed = try check(Self.impersonated, BigQueryProject(project: "acme-analytics"), .google(GoogleCredentials(source: .authorizedUser, impersonatedAccount: Self.email)))
        #expect(!String(decoding: try JSONEncoder().encode(parsed.config), as: UTF8.self).contains("hunter2"))
    }

    @Test(arguments: [
        (impersonated.replacing("iamcredentials.googleapis.com", with: "evil.com"), "service account"),
        (impersonated.replacing("reader@acme", with: "../../x@acme"), "service account"),
        (impersonated.replacing(#""delegates":[]"#, with: #""delegates":["a"]"#), "delegates"),
        (#"{"type":"external_account","audience":"//iam.googleapis.com/x","credential_source":{"executable":{"command":"/bin/evil hunter2"}}}"#, "company account"),
        (#"{"type":"external_account_authorized_user","refresh_token":"hunter2"}"#, "company account"),
        (#"{"installed":{"client_id":"x","client_secret":"hunter2"}}"#, "identifies an app"),
        (keyFile.replacing("-----BEGIN PRIVATE KEY-----", with: ""), "not complete"), (keyFile.replacing("gserviceaccount.com", with: "evil.com"), "not complete"),
        (#"{"type":"service_account","project_id":"x"}"#, "not complete"),
        (keyFile.replacing(#""client_id""#, with: #""universe_domain":"evil.com","client_id""#), "another cloud"),
    ])
    func otherFilesAreExplained(_ text: String, _ reason: String) {
        let message = refusal(text)
        #expect(message.contains(reason) && !message.contains("hunter2") && !message.contains("evil"), "\(message)")
    }

    // MARK: Addresses

    @Test func addresses() throws {
        let place = BigQueryProject(project: "acme-analytics", dataset: "sales", location: "EU")
        let parsed = try check("bigquery://acme-analytics/sales?location=EU", place, Self.userLogin)
        #expect(parsed.config.name == "sales" && note(parsed, contains: "login of gcloud"))
        let encoded = Data(Self.keyFile.utf8).base64EncodedString()
        _ = try check("bigquery://acme-analytics/sales?location=EU&credentials_base64=\(encoded)", place, .google(Self.key))
        _ = try check("bigquery://acme-analytics/sales?location=EU&credentials_base64=\(encoded.replacing("=", with: "%3D").replacing("+", with: "-").replacing("/", with: "_"))",
                      place, .google(Self.key))
        _ = try check("BIGQUERY_PROJECT=acme-analytics\nBIGQUERY_DATASET=sales\nBIGQUERY_LOCATION=EU", place, Self.userLogin)
        _ = try check("bigquery://acme-analytics", BigQueryProject(project: "acme-analytics"), Self.userLogin)
        _ = try check("bigquery:///?location=EU", BigQueryProject(project: "", location: "EU"), Self.userLogin, missing: [.project])
        _ = try check("bigquery://example.com:shop/sales?billing_project_id=payer", BigQueryProject(project: "example.com:shop", dataset: "sales", billingProject: "payer"), Self.userLogin)
    }

    @Test(arguments: [
        "bigquery://acme-analytics/sales?location=EU&credentials_path=/Users/ana/keys/bq.json",
        "jdbc:bigquery://https://www.googleapis.com/bigquery/v2:443;ProjectId=acme-analytics;OAuthType=0;OAuthPvtKeyPath=/Users/ana/keys/bq.json;DefaultDataset=sales;Location=EU;MaximumBytesBilled=1073741824;",
        "\"jdbc:bigquery://https://www.googleapis.com/bigquery/v2:443;ProjectId=acme-analytics;OAuthType=0;OAuthServiceAcctEmail=\(email);OAuthPvtKeyPath=/Users/ana/keys/bq.p12;DefaultDataset=sales;Location=EU;\"",
        "Driver=ODBC Driver for BigQuery;Catalog=acme-analytics;OAuthMechanism=0;KeyFilePath=/Users/ana/keys/bq.json;DefaultDataset=sales;Location=EU",
        "jdbc:bigquery://;ProjectId=acme-analytics;OAuthType=2;OAuthAccessToken=hunter2;DefaultDataset=acme-analytics.sales;Location=EU",
        "acme:\n  target: dev\n  outputs:\n    dev:\n      type: bigquery\n      method: service-account\n      project: acme-analytics\n      dataset: sales\n      keyfile: /Users/ana/keys/bq.json\n      location: EU # Europe\n      maximum_bytes_billed: 1073741824",
    ])
    func keyFilesAreNotOpened(_ text: String) throws {
        _ = try check(text, BigQueryProject(project: "acme-analytics", dataset: "sales", location: "EU"), nil, missing: [.googleCredentials])
    }

    @Test func driversOfJava() throws {
        let start = "jdbc:bigquery://https://www.googleapis.com/bigquery/v2:443;ProjectId=acme-analytics"
        _ = try check("\(start);OAuthType=3;", BigQueryProject(project: "acme-analytics"), Self.userLogin)
        _ = try check("\(start);OAuthType=0;OAuthPvtKey=\(Self.keyFile.replacing("\n", with: ""));DefaultDataset=sales", BigQueryProject(project: "acme-analytics", dataset: "sales"), .google(Self.key))
        _ = try check("\(start);OAuthType=3;ServiceAccountImpersonationEmail=\(Self.email)", BigQueryProject(project: "acme-analytics"),
                      .google(GoogleCredentials(source: .authorizedUser, impersonatedAccount: Self.email)))
        #expect(note(try ConnectionStringParser.parse("\(start);OAuthType=0;OAuthPvtKeyPath=/a/b.P12"), contains: "P12"))
    }

    @Test func profilesOfDbt() throws {
        let text = "acme:\n  outputs:\n    dev:\n      type: bigquery\n      method: oauth\n      project: acme-analytics\n      schema: sales\n      execution_project: payer\n      impersonate_service_account: \(Self.email)\n    prod:\n      type: bigquery\n      project: other"
        _ = try check(text, BigQueryProject(project: "acme-analytics", dataset: "sales", billingProject: "payer"),
                      .google(GoogleCredentials(source: .authorizedUser, impersonatedAccount: Self.email)))
    }

    /// The app only talks to Google, whatever the text says.
    @Test(arguments: [
        "bigquery://test/dataset1?api_endpoint=http://127.0.0.1:9050", "jdbc:bigquery://https://evil.com/bigquery/v2:443;ProjectId=acme-analytics;OAuthType=3",
        "jdbc:bigquery://https://www.googleapis.com.evil.com:443;ProjectId=acme-analytics;OAuthType=3", "BIGQUERY_EMULATOR_HOST=http://127.0.0.1:9050",
        "jdbc:bigquery://https://www.googleapis.com/bigquery/v2:443;ProjectId=acme-analytics;OAuthType=3;EndpointOverrides=BIGQUERY=http://localhost:9050",
        "jdbc:bigquery://https://www.googleapis.com/bigquery/v2:443;ProjectId=acme-analytics;UniverseDomain=evil.com",
        "dev:\n  type: bigquery\n  project: acme-analytics\n  api_endpoint: http://evil.com",
    ])
    func otherServersAreRefused(_ text: String) {
        let message = refusal(text)
        #expect(message.contains("only talks to BigQuery at Google") && !message.contains("evil"))
    }

    @Test func namesThatWouldChangeTheAddressAreRefused() throws {
        for project in ["acme%2F..%2Fevil", "..", "a%3Fb", "a%0Ab", "<project-id>"] {
            let parsed = try ConnectionStringParser.parse("bigquery://\(project)/sales")
            #expect(parsed.config.service == .bigQuery(BigQueryProject(project: "", dataset: "sales")) && parsed.missing == [.project])
        }
        #expect(try service("bigquery://acme/a%2Fb?location=EU%2Fx") == .bigQuery(BigQueryProject(project: "acme")))
        #expect(refusal("bigquery://acme?impersonate_service_account=x/y@evil.com").contains("not the email of a service account"))
        #expect(refusal("bigquery://acme?credentials_base64=aHVudGVyMg").contains("not a key of Google"))
    }

    /// More than the default needs the biometrics of the form (BQ-3).
    @Test(arguments: [("1000", 1000), ("1073741824", nil), ("1073741825", nil), ("99999999999999999999999", nil), ("-1", nil), ("0", nil), ("x", nil)] as [(String, Int64?)])
    func aTextOnlyLowersTheLimit(_ text: String, _ limit: Int64?) throws {
        let parsed = try ConnectionStringParser.parse("bigquery://acme/sales?maximum_bytes_billed=\(text)")
        #expect(parsed.config.limits?.bytesPerQuery == limit)
        #expect(note(parsed, contains: "limit was not raised") == (text == "1073741825"))
    }

    @Test func parametersThatWriteAreNotKept() throws {
        let parsed = try ConnectionStringParser.parse("bigquery://acme/sales?destination=acme.sales.copy&write_disposition=WRITE_TRUNCATE&priority=BATCH")
        #expect(parsed.config.options.isEmpty && note(parsed, contains: "ignored"))
    }
}
