import DBCore
import Foundation

/// Files that were made once for these tests with `openssl`, and that protect nothing.
enum Samples {
    static let passphrase = "swordfish"

    static let key = """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgrGBlWFvWkWjPG0/7
    1TtsV4jy3tbmWevi7N+tlijSEuGhRANCAAQ5l+Zd3WBVp/OCKmkWLQbeCTgVl0eq
    HFPJq7DZBJLlRVIDf2cXTHnt6Dvlrzs4kUkK72Rtklr+fJaMKEpapxUi
    -----END PRIVATE KEY-----
    """

    /// Of `ada@example.com`, with `key`.
    static let certificate = """
    -----BEGIN CERTIFICATE-----
    MIIBajCCARCgAwIBAgIULivmcq9EbB3Co8qg6cmo9ceMVLMwCgYIKoZIzj0EAwIw
    GjEYMBYGA1UEAwwPYWRhQGV4YW1wbGUuY29tMCAXDTI2MTIyMzAxNDAzM1oYDzIx
    MjYxMTI5MDE0MDMzWjAaMRgwFgYDVQQDDA9hZGFAZXhhbXBsZS5jb20wWTATBgcq
    hkjOPQIBBggqhkjOPQMBBwNCAAQ5l+Zd3WBVp/OCKmkWLQbeCTgVl0eqHFPJq7DZ
    BJLlRVIDf2cXTHnt6Dvlrzs4kUkK72Rtklr+fJaMKEpapxUiozIwMDAdBgNVHQ4E
    FgQUjwdKL1vcDnhS3/oyE0XzDMV+HscwDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjO
    PQQDAgNIADBFAiEA5RuCqMdYAvVpeAqFWdg/sobK2TGFYgIekQNg5+m3go8CIAU4
    qfnO+VsQygQuWSrKLO0jEsUbLecEcs3lHKc2h+uu
    -----END CERTIFICATE-----
    """

    /// `key` with `passphrase`.
    static let encryptedKey = """
    -----BEGIN ENCRYPTED PRIVATE KEY-----
    MIH0MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBBUp+kqqGRjc2AAdGk/
    WYUnAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBKgQQ8SpOF0GQec28xVaC
    TMOF+QSBkJUV/zAy83SgGww/oq6jh5867rxT+UqPVv2q9CsWwt+gvuGrPhpBMA1A
    wyGt470GO1FX61j/KY5fCH11SbCGUuHe+jc/KEfYKIcv45iklm4fgfuQa3JbIg0d
    FKOEC8CZNAbHUGbqFSmh7fGMYzuc9H5FTiYiaqIXVziscnTckDHapb4ilzKBAHcE
    DRoGiFM89Q==
    -----END ENCRYPTED PRIVATE KEY-----
    """

    /// Both, with `passphrase`.
    static let pkcs12 = Data(base64Encoded: """
    MIIEFAIBAzCCA8IGCSqGSIb3DQEHAaCCA7MEggOvMIIDqzCCAloGCSqGSIb3DQEHBqCCAkswggJHAgEAMIICQAYJKoZIhvcNAQcB
    MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBDd9sJ9QflF5gsLcAAVnp6FAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFl
    AwQBKgQQ2dDr4Q9Le1i0YJWp05DnG4CCAdByxGVDslsptbPxMtJjZ9v9nTLPYuh5UulLIHN7veVvYh32DRNpb+Pj2iLvuIG3djOJ
    vM4RaU7FkWVqGrhIBAL3rn+wPWKMgoKCT2C30uwBIwx2Y/vukPPWTZZRnuaFImnfXnQTEtoHEslgjpghgw09rBr41JRZCeBtQ6EB
    qA2de7nA/ZUHZq9m3PhJeffQiB3r+faZMA+z29J7Xm/H+VEUpRs0/wut5c63MOR4EBk5DffMNl0cr0lYGGeSrMMErfSGUXG6Ra0+
    a1dZJpVQBsE8kysLDUYQ3n6ioe6lumVub2Rp70ZhYI3/1AMsEB4TKKTCaK9Uebap003oj2EOkDXxK5MT5u9Bq+PhkCea8kAn6DxP
    SJZaB2m2BRSmAr2RNTEgU3tHWO0dt/Ne1GSYfJ26rVaQ8MeJGJ4xVfNLf/RLmOlOPXYkjcdSksIv6tUoF5AVUvqeUvCTyQTjBXK9
    Iv/yiZkoFk+P+Ty19JgzlM1AhdEPHFic6mCgFp5DqM92ruih9HDjxfna6kmpYJHjxnOUr//79/JBfayKckrAAuO+YHyJEJzU4QUz
    ovzH3TNPHN7d/7oaZZPGctsd0I/1luOi4Yo52BjcTylSU/CiUJ6lXzCCAUkGCSqGSIb3DQEHAaCCAToEggE2MIIBMjCCAS4GCyqG
    SIb3DQEMCgECoIH3MIH0MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBCSzQCCisibistj9EM2RSDlAgIIADAMBggqhkiG
    9w0CCQUAMB0GCWCGSAFlAwQBKgQQkicCdr3jn4RU90SE0TTBIwSBkGN11MP7dTtBlHNofcBUpHKayverInz2vgWcD/7bhPlBL8bi
    LFYem4QbwhmbRcRuzo/9PLfKyI4NFxjWoCbr4tQC3jfTJeHkDoczIQpXmCcdPRXSnposnweACmSfg+IxZXME84P0NZ56GKEOU8Xs
    akdc0LxXjyL2/VMqUcCpcR2zwHzNvBvzcqQ1foJ0RgdZNTElMCMGCSqGSIb3DQEJFTEWBBRKESJo55IFeuOu8BMKndWVSEgy6DBJ
    MDEwDQYJYIZIAWUDBAIBBQAEIOgEZOlLe0UWe3hPB0dVXjmXYuWW9C2wEEQVHD0zlWcBBBAL9OtJVs7PqaOO+4+YpWH4AgIIAA==
    """, options: .ignoreUnknownCharacters) ?? Data()

    static let account = "0123456789abcdef0123456789abcdef", database = "11111111-2222-4333-8444-555555555555"
    static let token = "cfut_FAKEfakeFAKEfakeFAKEfakeFAKEfakeFAKEfake00000000"
    static let reader = "reader@acme-analytics.iam.gserviceaccount.com"

    static let serviceAccount = ServiceAccountKey(email: reader, keyID: "370ab79b", privateKey: key)

    /// The JSON that Google gives. Its addresses are not of Google, and nobody follows them.
    static let keyFile = """
    {"type":"service_account","project_id":"acme-analytics","private_key_id":"370ab79b","private_key":"\(key.replacing("\n", with: "\\n"))",
    "client_email":"\(reader)","token_uri":"https://evil.example.com/token"}
    """
}

/// A folder with files that disappears with the value.
final class TemporaryFolder {
    let url = URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory(), directoryHint: .isDirectory).appending(path: "form-tests-\(UUID().uuidString)", directoryHint: .isDirectory)

    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }

    func file(_ name: String, _ data: Data) throws -> URL {
        let file = url.appending(path: name)
        try data.write(to: file)
        return file
    }

    func file(_ name: String, _ text: String) throws -> URL { try file(name, Data(text.utf8)) }
}

/// A connection to a service, with a name and an alias of its own.
func makeService(_ name: String, _ service: ConnectionService, host: HostPort? = nil, token: String? = nil, tls: TLSMode? = nil,
                 authentication: Authentication? = nil, environment: ConnectionEnvironment = .development, access: AgentAccess = .readOnly) -> ConnectionConfig {
    ConnectionConfig(name: name, engine: service.engine, hosts: host.map { [$0] } ?? [], password: token,
                     tls: TLSConfig(mode: tls ?? (service.hasHost ? .verifyFull : .disable)), environment: environment, alias: ConnectionAlias.slugify(name),
                     agentAccess: access, service: service, authentication: authentication)
}
