import DBCore
@testable import DBNet
import Foundation
import Security
import Synchronization
import Testing

/// Answers as Google does. Nothing leaves this process.
private final class FakeGoogle: HTTPExchanging {
    struct Call: Sendable { let url: String, headers: [String: String], token: String?, body: String }
    private let made = Mutex<[Call]>([])
    private let answer: @Sendable (String, Int) async throws -> HTTPResponse
    var calls: [Call] { made.withLock { $0 } }

    /// - Parameter answer: By the last part of the address and how many calls there were.
    init(_ answer: @escaping @Sendable (String, Int) async throws -> HTTPResponse) { self.answer = answer }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let url = request.url.absoluteString
        let count = made.withLock {
            $0.append(Call(url: url, headers: request.headers, token: request.bearerToken, body: String(decoding: request.body ?? Data(), as: UTF8.self)))
            return $0.count
        }
        return try await answer(String(url.split(whereSeparator: { "/:".contains($0) }).last ?? ""), count)
    }

    func form(_ index: Int) -> [String: String] {
        guard calls.indices.contains(index) else { return [:] }
        let pairs = calls[index].body.split(separator: "&").map { $0.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? "" } }
        return Dictionary(pairs.map { ($0[0], $0[1]) }) { $1 }
    }
}

private func json(_ text: String, status: Int = 200) -> HTTPResponse { HTTPResponse(status: status, body: Data(text.utf8)) }

/// BQ-1.
@Suite(.timeLimit(.minutes(1))) final class GoogleTokensTests {
    private static let readOnly: Set = [GoogleScope.bigQueryReadOnly]
    private static let robot = "reader@acme.iam.gserviceaccount.com"
    private let certificates: TestCertificates
    private let file: URL
    private let clock = TestClock()

    init() throws {
        certificates = try TestCertificates.shared.get()
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        file = URL(filePath: base, directoryHint: .isDirectory).appending(path: "dbnet-adc-\(UUID().uuidString).json")
    }

    deinit { try? FileManager.default.removeItem(at: file) }

    private func tokens(_ google: FakeGoogle) -> GoogleTokens { GoogleTokens(exchange: google, loginFile: file) { [clock] in clock.now } }

    private func key(_ id: String = "key-1") throws -> GoogleCredentials {
        GoogleCredentials(source: .serviceAccount(ServiceAccountKey(email: Self.robot, keyID: id, privateKey: String(decoding: try certificates.data("client.key"), as: UTF8.self))))
    }

    private func logIn(_ content: String = #"{"type":"authorized_user","client_id":"id","client_secret":"client+secret","refresh_token":"1//refresh&secret","quota_project_id":"acme"}"#) throws {
        try Data(content.utf8).write(to: file)
    }

    private func failure(_ operation: () async throws -> GoogleAccessToken) async -> DBError? {
        do { _ = try await operation() } catch { return error as? DBError }
        return nil
    }

    // MARK: Service accounts

    @Test func signsForAServiceAccount() async throws {
        let google = FakeGoogle { path, _ in
            path == "tokeninfo" ? json(#"{"scope":"https://www.googleapis.com/auth/bigquery.readonly","expires_in":"3599"}"#)
                : json(#"{"access_token":"ya29.a","expires_in":3599,"token_type":"Bearer"}"#)
        }
        let token = try await tokens(google).token(for: key(), scopes: Self.readOnly)
        #expect(token.value == "ya29.a" && token.scopes == Self.readOnly && token.isLimited(to: Self.readOnly) && token.quotaProject == nil)
        #expect(token.expiration == clock.now.addingTimeInterval(3599))

        #expect(google.calls.map(\.url) == ["https://oauth2.googleapis.com/token", "https://oauth2.googleapis.com/tokeninfo"])
        let form = google.form(0)
        #expect(form["grant_type"] == "urn:ietf:params:oauth:grant-type:jwt-bearer")
        let parts = (form["assertion"] ?? "").split(separator: ".").map(String.init)
        try #require(parts.count == 3)
        let decoded = parts.map { part in
            let text = part.replacing("-", with: "+").replacing("_", with: "/")
            return Data(base64Encoded: text + String(repeating: "=", count: (4 - text.count % 4) % 4)) ?? Data()
        }
        #expect(String(decoding: decoded[0], as: UTF8.self) == #"{"alg":"RS256","kid":"key-1","typ":"JWT"}"#)
        let start = Int(clock.now.timeIntervalSince1970)
        #expect(String(decoding: decoded[1], as: UTF8.self) == #"{"aud":"https://oauth2.googleapis.com/token","exp":\#(start + 3600),"iat":\#(start),"iss":"\#(Self.robot)","scope":"https://www.googleapis.com/auth/bigquery.readonly"}"#)
        let block = try #require(PEMBlock.all(in: certificates.data("client.pem")).first)
        let certificate = try #require(SecCertificateCreateWithData(nil, block.content as CFData))
        let publicKey = try #require(SecCertificateCopyKey(certificate))
        #expect(SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, Data("\(parts[0]).\(parts[1])".utf8) as CFData, decoded[2] as CFData, nil))
    }

    @Test func keepsTheTokenUntilShortlyBeforeItEnds() async throws {
        let google = FakeGoogle { path, count in path == "tokeninfo" ? json("{}") : json(#"{"access_token":"ya29.\#(count)","expires_in":3600}"#) }
        let tokens = tokens(google), ask = { [self] (id: String, scopes: Set<String>) in try await tokens.token(for: key(id), scopes: scopes).value }
        let first = try await ask("key-1", Self.readOnly)
        #expect(try await ask("key-1", Self.readOnly) == first)
        // Neither another key nor other permissions get it.
        #expect(try await ask("key-2", Self.readOnly) != first)
        #expect(try await ask("key-1", [GoogleScope.bigQuery]) != first)
        clock.advance(by: 3299)
        #expect(try await ask("key-1", Self.readOnly) == first)
        clock.advance(by: 2)
        let second = try await tokens.token(for: key(), scopes: Self.readOnly)
        #expect(second.value != first)
        tokens.forget(second)
        #expect(try await ask("key-1", Self.readOnly) != second.value)
    }

    @Test func explainsAKeyThatIsNotGood() async throws {
        let google = FakeGoogle { _, _ in json(#"{"error":"invalid_grant","error_description":"Invalid JWT Signature."}"#, status: 400) }
        #expect(await failure { try await tokens(google).token(for: key(), scopes: Self.readOnly) }
            == .authentication("Google rejected the key of the service account. It may be deleted, or the clock of this Mac may be wrong. Invalid JWT Signature."))
        let broken = GoogleCredentials(source: .serviceAccount(ServiceAccountKey(email: Self.robot, keyID: "x", privateKey: "secret")))
        let error = await failure { try await tokens(google).token(for: broken, scopes: Self.readOnly) }
        #expect(error == .authentication("The private key of the service account could not be read. Use the JSON file as Google gives it."))
        #expect(google.calls.count == 1)
    }

    // MARK: The login of gcloud

    @Test func refreshesTheLoginOfTheUser() async throws {
        try logIn()
        let google = FakeGoogle { _, _ in
            json(#"{"access_token":"ya29.a","expires_in":3599,"scope":"openid https://www.googleapis.com/auth/bigquery.readonly https://www.googleapis.com/auth/userinfo.email"}"#)
        }
        let token = try await tokens(google).token(for: GoogleCredentials(source: .authorizedUser), scopes: Self.readOnly)
        #expect(token.isLimited(to: Self.readOnly) && token.quotaProject == "acme" && token.scopes?.count == 3)
        #expect(google.calls.count == 1)
        #expect(google.form(0) == ["grant_type": "refresh_token", "client_id": "id", "client_secret": "client+secret", "refresh_token": "1//refresh&secret",
                                   "scope": GoogleScope.bigQueryReadOnly])
        let other = try await tokens(google).token(for: GoogleCredentials(source: .authorizedUser, quotaProject: "other"), scopes: Self.readOnly)
        #expect(other.quotaProject == "other")
    }

    /// The scopes that Google gave are what counts, not the ones that were asked for.
    @Test(arguments: [
        ("https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/bigquery.readonly", false),
        ("https://www.googleapis.com/auth/bigquery https://www.googleapis.com/auth/bigquery.readonly", false),
        ("https://www.googleapis.com/auth/bigquery.readonly", true),
    ]) func reportsWhatTheTokenReallyAllows(scopes: String, isLimited: Bool) async throws {
        try logIn()
        let google = FakeGoogle { _, _ in json(#"{"access_token":"ya29.a","expires_in":3599,"scope":"\#(scopes)"}"#) }
        #expect(try await tokens(google).token(for: GoogleCredentials(source: .authorizedUser), scopes: Self.readOnly).isLimited(to: Self.readOnly) == isLimited)
    }

    @Test func neverCallsLimitedWhatNobodyConfirmed() async throws {
        for answer in [json("{}"), json("no", status: 500), json(#"{"error":"invalid_token"}"#, status: 400), json(#"{"scope":""}"#)] {
            let google = FakeGoogle { path, _ in path == "tokeninfo" ? answer : json(#"{"access_token":"ya29.a","expires_in":3599}"#) }
            // An empty list also lacks what was asked for.
            guard let token = try? await tokens(google).token(for: key(), scopes: Self.readOnly) else { continue }
            #expect(!token.isLimited(to: Self.readOnly))
        }
        let google = FakeGoogle { path, _ in
            if path == "tokeninfo" { throw DBError.connection("lost") }
            return json(#"{"access_token":"ya29.a","expires_in":3599}"#)
        }
        let token = try await tokens(google).token(for: key(), scopes: Self.readOnly)
        #expect(token.scopes == nil && !token.isLimited(to: Self.readOnly))
        #expect(!GoogleAccessToken(value: "x", expiration: .now, scopes: []).isLimited(to: Self.readOnly))
    }

    @Test func aTokenThatAllowsLessIsAnError() async throws {
        try logIn()
        let google = FakeGoogle { _, _ in json(#"{"access_token":"ya29.a","expires_in":3599,"scope":"openid"}"#) }
        guard case .unsupported = await failure({ try await tokens(google).token(for: GoogleCredentials(source: .authorizedUser), scopes: Self.readOnly) }) else {
            return #expect(Bool(false))
        }
    }

    /// The normal login of `gcloud` cannot give `bigquery.readonly`.
    @Test func explainsWhatALoginCannotGive() async throws {
        try logIn()
        let google = FakeGoogle { _, _ in json(#"{"error":"invalid_scope","error_description":"Bad Request"}"#, status: 400) }
        let error = await failure { try await tokens(google).token(for: GoogleCredentials(source: .authorizedUser), scopes: Self.readOnly) }
        guard case .unsupported(let message) = error else { return #expect(Bool(false)) }
        #expect(message.contains(GoogleCredentials.loginCommand))
        // Another command would not give the one that is asked for, or would take away what other tools use.
        for scope in Self.readOnly.union(["openid", GoogleScope.cloudPlatform, "https://www.googleapis.com/auth/userinfo.email", "https://www.googleapis.com/auth/sqlservice.login"]) {
            #expect(GoogleCredentials.loginCommand.split(whereSeparator: { "=,".contains($0) }).contains(Substring(scope)))
        }
    }

    @Test func explainsALoginThatEnded() async throws {
        try logIn()
        let google = FakeGoogle { _, _ in json(#"{"error":"invalid_grant","error_description":"reauth related error (invalid_rapt)"}"#, status: 400) }
        #expect(await failure { try await tokens(google).token(for: GoogleCredentials(source: .authorizedUser), scopes: Self.readOnly) }
            == .authentication("Your login of the Google Cloud CLI is not valid anymore. Run “\(GoogleCredentials.loginCommand)”."))
    }

    @Test func readsTheFileEachTime() async throws {
        let google = FakeGoogle { _, count in json(#"{"access_token":"ya29.\#(count)","expires_in":3599,"scope":"\#(GoogleScope.bigQuery)"}"#) }
        let tokens = tokens(google), user = GoogleCredentials(source: .authorizedUser), scopes: Set = [GoogleScope.bigQuery]
        guard case .authentication(let message) = await failure({ try await tokens.token(for: user, scopes: scopes) }) else { return #expect(Bool(false)) }
        #expect(message.contains(GoogleCredentials.loginCommand))
        try logIn()
        #expect(try await tokens.token(for: user, scopes: scopes).value == "ya29.1")
        #expect(try await tokens.token(for: user, scopes: scopes).value == "ya29.1")
        try logIn(#"{"type":"authorized_user","client_id":"id","client_secret":"s","refresh_token":"another"}"#)
        #expect(try await tokens.token(for: user, scopes: scopes).value == "ya29.2")
        try FileManager.default.removeItem(at: file)
        #expect(await failure { try await tokens.token(for: user, scopes: scopes) } != nil)
    }

    @Test(arguments: ["", "{}", "[]", "null", #"{"type":"authorized_user"}"#, #"{"type":"impersonated_service_account"}"#, #"{"type":5}"#,
                      #"{"type":"external_account_authorized_user","refresh_token":"secret"}"#, #"{"type":"new_kind","refresh_token":"secret"}"#,
                      String(repeating: "[", count: 100_000), String(repeating: " ", count: 2 << 20)])
    func explainsFilesThatItCannotUse(content: String) async throws {
        try logIn(content)
        let google = FakeGoogle { _, _ in json("{}") }
        let error = await failure { try await tokens(google).token(for: GoogleCredentials(source: .authorizedUser), scopes: Self.readOnly) }
        #expect(error != nil && !"\(String(describing: error))".contains("secret"))
        #expect(google.calls.isEmpty)
    }

    // MARK: Acting as a service account

    private static let impersonation = #"{"accessToken":"ya29.robot","expireTime":"2027-01-15T09:00:00Z"}"#

    @Test func actsAsAServiceAccount() async throws {
        try logIn()
        let google = FakeGoogle { path, _ in
            switch path {
            case "token": json(#"{"access_token":"ya29.person","expires_in":3599,"scope":"\#(GoogleScope.cloudPlatform)"}"#)
            case "tokeninfo": json(#"{"scope":"\#(GoogleScope.bigQueryReadOnly)"}"#)
            default: json(Self.impersonation)
            }
        }
        let credentials = GoogleCredentials(source: .authorizedUser, impersonatedAccount: Self.robot)
        let token = try await tokens(google).token(for: credentials, scopes: Self.readOnly)
        #expect(token.value == "ya29.robot" && token.isLimited(to: Self.readOnly))
        #expect(google.form(0)["scope"] == GoogleScope.cloudPlatform)
        #expect(google.calls[1].url == "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/\(Self.robot):generateAccessToken")
        #expect(google.calls[1].token == "ya29.person" && google.calls[1].headers["X-Goog-User-Project"] == "acme")
        #expect(google.calls[1].body.contains("bigquery.readonly"))
        #expect(google.form(2)["access_token"] == "ya29.robot")
    }

    /// The address in the file only says which account.
    @Test func neverFollowsTheAddressesOfAFile() async throws {
        let user = #"{"type":"authorized_user","client_id":"id","client_secret":"s","refresh_token":"r","token_uri":"https://evil.example.com/token"}"#
        try logIn(#"{"type":"impersonated_service_account","source_credentials":\#(user),"token_uri":"https://evil.example.com","service_account_impersonation_url":"https://evil.example.com/v1/projects/-/serviceAccounts/\#(Self.robot):generateAccessToken"}"#)
        let google = FakeGoogle { path, _ in path == "token" ? json(#"{"access_token":"ya29.a","expires_in":3599,"scope":"\#(GoogleScope.cloudPlatform)"}"#) : json(Self.impersonation) }
        #expect(try await tokens(google).token(for: GoogleCredentials(source: .authorizedUser), scopes: Self.readOnly).value == "ya29.robot")
        #expect(google.calls.count == 3)
        #expect(google.calls.allSatisfy { $0.url.hasPrefix("https://oauth2.googleapis.com/") || $0.url.hasPrefix("https://iamcredentials.googleapis.com/") })
    }

    @Test(arguments: ["ana@acme.io", "x/../../y@acme.iam.gserviceaccount.com", "x@evil.com/.gserviceaccount.com", "@acme.iam.gserviceaccount.com", "a@b@acme.iam.gserviceaccount.com",
                      "x?y@acme.iam.gserviceaccount.com", "..@acme.iam.gserviceaccount.com", "\u{430}@acme.iam.gserviceaccount.com", ""])
    func onlyActsAsServiceAccounts(account: String) async throws {
        try logIn()
        let google = FakeGoogle { _, _ in json(#"{"access_token":"ya29.a","expires_in":3599,"scope":"\#(GoogleScope.cloudPlatform)"}"#) }
        let credentials = GoogleCredentials(source: .authorizedUser, impersonatedAccount: account)
        guard case .authentication = await failure({ try await tokens(google).token(for: credentials, scopes: Self.readOnly) }) else { return #expect(Bool(false)) }
        #expect(google.calls.isEmpty)
    }

    @Test func explainsThatItMayNotAct() async throws {
        try logIn()
        let google = FakeGoogle { path, _ in
            path == "token" ? json(#"{"access_token":"ya29.a","expires_in":3599,"scope":"\#(GoogleScope.cloudPlatform)"}"#)
                : json(#"{"error":{"code":403,"message":"Permission 'iam.serviceAccounts.getAccessToken' denied","status":"PERMISSION_DENIED"}}"#, status: 403)
        }
        let credentials = GoogleCredentials(source: .authorizedUser, impersonatedAccount: Self.robot)
        #expect(await failure { try await tokens(google).token(for: credentials, scopes: Self.readOnly) }
            == .authentication("Your account cannot act as “\(Self.robot)”. It needs the role Service Account Token Creator on it. Permission 'iam.serviceAccounts.getAccessToken' denied"))
    }

    // MARK: Secrets

    @Test func nothingPrintsATokenNorAKey() async throws {
        try logIn()
        let login = try GoogleLogin(file: file)
        let token = GoogleAccessToken(value: "ya29.secret", expiration: .now, scopes: nil)
        for value in [login, token] as [Any] {
            var dumped = ""
            dump(value, to: &dumped)
            #expect(!"\(value) \(String(reflecting: value)) \(dumped)".contains("secret"))
        }
        let google = FakeGoogle { _, _ in json(#"{"error":"other","error_description":"token ya29.secret and eyJsecret were wrong"}"#, status: 401) }
        let error = await failure { try await tokens(google).token(for: GoogleCredentials(source: .authorizedUser), scopes: Self.readOnly) }
        #expect(error == .authentication("Google did not give access: token … and … were wrong"))
    }

    @Test func theRealClientOnlyKnowsTwoHosts() async {
        #expect(HTTPHosts(["oauth2.googleapis.com", "iamcredentials.googleapis.com"]).contains("oauth2.googleapis.com"))
        #expect([GoogleTokens.tokenAddress, GoogleTokens.informationAddress, GoogleTokens.accountsAddress].allSatisfy { $0.scheme == "https" })
    }
}
