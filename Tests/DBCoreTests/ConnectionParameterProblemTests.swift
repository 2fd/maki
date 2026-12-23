import DBCore
import Foundation
import Testing

/// What the text asks for its safety and nobody applies stops the connection (SVC-2).
@Suite("Connection parameters that protect")
struct ConnectionParameterProblemTests {
    private func problems(_ text: String) throws -> [String] {
        let parsed = try ConnectionStringParser.parse(text)
        for problem in parsed.config.parameterProblems {
            #expect(parsed.notes.contains(problem.message) && problem.localizedDescription == problem.message)
            #expect(!problem.message.contains("hunter2"))
        }
        return parsed.config.parameterProblems.map(\.parameter)
    }

    @Test(arguments: [
        "readOnly=true", "require_auth=scram-sha-256", "requirepeer=postgres", "gssencmode=require", "ssl_min_protocol_version=TLSv1.3", "sslcrl=/a/b.crl", "sslcrldir=/a", "sslcert=/a/b.crt",
        "sslkey=/a/b.key",
    ])
    func ofPostgres(_ parameter: String) throws {
        let name = try #require(parameter.split(separator: "=").first)
        #expect(try problems("postgres://ana:hunter2@db.acme.io/shop?\(parameter)") == [String(name)])
    }

    /// Its driver applies the first ones, or refuses to connect (PG-2).
    @Test(arguments: [
        "channel_binding=require", "channelBinding=require", "channel_binding=sure", "target_session_attrs=read-write", "target_session_attrs=standby", "targetServerType=primary",
        "options=-c%20default_transaction_read_only%3Don", "options=-c%20role%3Dreader", "sslnegotiation=direct", "hostaddr=10.0.0.5", "readOnly=false",
        "gssencmode=prefer", "ssl_min_protocol_version=TLSv1.2", "application_name=x", "connect_timeout=5", "sslpassword=hunter2", "sslcert=/a/b.crt&sslcertmode=disable", "pgbouncer=true",
    ])
    func harmless(_ parameters: String) throws { #expect(try problems("postgres://ana:hunter2@db.acme.io/shop?\(parameters)").isEmpty) }

    @Test func ofTheOtherEngines() throws {
        #expect(try problems("mysql://db.acme.io/shop?ssl-cert=/a.pem&ssl-key=/a.key") == ["ssl-cert"])
        #expect(try problems("mysql://db.acme.io/shop?tls-version=TLSv1.3") == ["tls-version"])
        #expect(try problems("mysql://db.acme.io/shop?tls-version=TLSv1.2,TLSv1.3").isEmpty)
        #expect(try problems("jdbc:mysql://db.acme.io/shop?sessionVariables=transaction_read_only=1") == ["sessionVariables"])
        #expect(try problems("jdbc:mysql://db.acme.io/shop?trustCertificateKeyStoreUrl=file:/a.jks") == ["trustCertificateKeyStoreUrl"])
        #expect(try problems("rediss://cache.acme.io?ssl_certfile=/a.pem&ssl_keyfile=/a.key") == ["ssl_certfile"])
        #expect(try problems("mongodb://db.acme.io/?tls=true&tlsCRLFile=/a.pem&proxyHost=proxy.acme.io") == ["proxyHost", "tlsCRLFile"])
        #expect(try problems("jdbc:mysql://db.acme.io/shop?channel_binding=require&targetServerType=primary") == ["channel_binding", "targetServerType"])
        #expect(try problems("mongodb://db.acme.io/?readPreference=secondary&w=majority&replicaSet=rs0").isEmpty)
        #expect(try problems("redis-cli --tls --cert /a.pem --key /a.key -h cache.acme.io") == ["ssl_certfile"])
    }

    @Test func removingTheParameterResolvesIt() throws {
        var config = try ConnectionStringParser.parse("postgres://db.acme.io/shop?gssencmode=require").config
        config.options = [:]
        #expect(config.parameterProblems.isEmpty)
        // It is not a damage of the vault: an older version could save such a connection.
        config.options = ["gssencmode": "require"]
        #expect(config.problem == nil && config.parameterProblems.count == 1)
    }

    @Test func theRestIsReportedByName() throws {
        let parsed = try ConnectionStringParser.parse("postgres://ana@db.acme.io/shop?pgbouncer=true&connection_limit=1&application_name=web")
        #expect(note(parsed, contains: "do nothing here: “connection_limit” and “pgbouncer”"))
        for applied in ["application_name=web", "channel_binding=require&connect_timeout=5&hostaddr=10.0.0.5&options=-c%20a%3Db&sslnegotiation=direct&target_session_attrs=any"] {
            #expect(!note(try ConnectionStringParser.parse("postgres://ana@db.acme.io/shop?\(applied)"), contains: "do nothing"))
        }
        #expect(!note(try ConnectionStringParser.parse("mysql://ana@db.acme.io/shop?connect_timeout=5"), contains: "do nothing"))
    }

    /// With an unescaped `&`, what looks like the name of a parameter is a part of the password.
    @Test func namesThatNobodyKnowsAreNotRepeated() throws {
        let parsed = try ConnectionStringParser.parse("jdbc:postgresql://db.acme.io/shop?user=ana&password=abc&hunter2=x")
        #expect(note(parsed, contains: "One parameter of the text") && !parsed.notes.joined().contains("hunter2"))
    }

    // MARK: Checks that nobody does

    /// Whatever a client calls it, a check that the text asks for is not dropped in silence.
    @Test(arguments: [
        ("mysql://db.acme.io/x?ssl-mode=DISABLED&ssl_verify_cert=true", "ssl_verify_cert"), ("mysql://db.acme.io/x?ssl=false&ssl_verify_identity=true", "ssl_verify_identity"),
        ("mysql://db.acme.io/x?sslVerify=1", "sslVerify"), ("mysql://db.acme.io/x?tls_verify=true", "tls_verify"), ("mysql://db.acme.io/x?verify_ssl=yes", "verify_ssl"),
        ("postgres://db.acme.io/x?sslmode=require&sslVerifyPeer=on", "sslVerifyPeer"), ("mysql://db.acme.io/x?ssl_skip_verify=false", "ssl_skip_verify"),
        ("mysql://db.acme.io/x?ssl_capath=/etc/ssl/certs", "ssl_capath"), ("mysql://db.acme.io/x?ssl-mode=VERIFY_CA&ssl-capath=/a", "ssl-capath"), ("mysql -h db.acme.io --ssl-capath=/a", "ssl-capath"),
        ("redis-cli --tls --insecure -h cache.acme.io --cacertdir /a", "ssl_ca_path"), ("jdbc:mariadb://db.acme.io/x?ssl-fp=AB:CD", "ssl-fp"),
        ("postgres://db.acme.io/x?sslcertmode=require", "sslcertmode"), ("redis://cache.acme.io?ssl_min_version=TLSv1_3", "ssl_min_version"), ("rediss://cache.acme.io?ssl_min_version=TLSVersion.TLSv1_3", "ssl_min_version"),
        ("mysql://db.acme.io/x?tls_versions=TLSv1.3", "tls_versions"), ("redis://cache.acme.io?ssl=false&ssl_cert_reqs=required", "ssl_cert_reqs"),
        ("mysql://db.acme.io/x?ssl=false&rejectUnauthorized=true", "rejectUnauthorized"), ("jdbc:mysql://db.acme.io/x?useSSL=false&verifyServerCertificate=true", "verifyServerCertificate"),
        ("mysql://db.acme.io/x?ssl=false&ssl_check_hostname=true", "ssl_check_hostname"), ("mysql://db.acme.io/x?ssl_ca_bundle=/a.pem", "ssl_ca_bundle"), ("mysql://db.acme.io/x?sslProtocol=TLSv1.3", "sslProtocol"),
    ])
    func aCheckThatIsNotDoneStopsTheConnection(_ text: String, _ parameter: String) throws { #expect(try problems(text) == [parameter]) }

    @Test(arguments: [
        "mysql://db.acme.io/x?ssl-mode=VERIFY_IDENTITY&sslVerify=1", "mysql://db.acme.io/x?sslVerify=0", "mysql://db.acme.io/x?ssl_verify=none", "mysql://db.acme.io/x?tls_insecure_skip_verify=true",
        "mysql://db.acme.io/x?ssl-mode=VERIFY_IDENTITY&ssl-capath=/a", "redis://cache.acme.io?ssl_min_version=TLSv1_2", "mysql://db.acme.io/x?tls_versions=TLSv1_2,TLSv1_3", "postgres://db.acme.io/x?ssl_max_protocol_version=TLSv1.3",
        "postgres://db.acme.io/x?sslcertmode=allow", "postgres://db.acme.io/x?sslcertmode=disable",
    ])
    func aCheckThatIsDoneOrNotAskedForDoesNot(_ text: String) throws { #expect(try problems(text).isEmpty) }

    @Test func aStricterModeOrAFileResolvesThem() throws {
        var config = try ConnectionStringParser.parse("mysql://db.acme.io/x?ssl_capath=/a&tls_verify=true").config
        #expect(config.parameterProblems.map(\.parameter) == ["ssl_capath", "tls_verify"])
        config.tls = TLSConfig(mode: .verifyCA, caCertificatePath: "/a/ca.pem")
        #expect(config.parameterProblems.map(\.parameter) == ["tls_verify"])
        config.tls.mode = .verifyFull
        #expect(config.parameterProblems.isEmpty)
        // One that an older version saved, when it did not know these.
        config.options = ["ssl_verify_cert": "true", "ssl_verify_identity": "true"]
        config.tls = TLSConfig(mode: .prefer)
        #expect(config.parameterProblems.count == 2)
    }

    /// `sslcertmode` asks for what is already in the problem of the certificate.
    @Test func theCertificateHasOneProblem() throws {
        #expect(try problems("postgres://db.acme.io/x?sslcertmode=require&sslcert=/a.crt&sslkey=/a.key") == ["sslcert"])
        var config = try ConnectionStringParser.parse("postgres://db.acme.io/x?sslcertmode=require").config
        config.setClientIdentity(ClientIdentity(format: .pem, certificate: Data("c".utf8), privateKey: Data("k".utf8), passphrase: nil))
        #expect(config.parameterProblems.isEmpty && config.options.isEmpty)
    }

    // MARK: Notes

    /// The form asks for the files of the certificate: to say at the same time that they do nothing is not true.
    @Test(arguments: [
        "postgresql://ana@34.10.20.30/shop?sslmode=verify-ca&sslrootcert=/a/server-ca.pem&sslcert=client-cert.pem&sslkey=client-key.pem", "psql \"sslmode=verify-ca sslrootcert=/a/ca.pem sslcert=c.pem sslkey=k.pem hostaddr=34.10.20.30 user=ana dbname=shop\"",
        "postgresql://root@db.acme.io:26257/defaultdb?sslcert=certs%2Fclient.root.crt&sslkey=certs%2Fclient.root.key&sslmode=verify-full&sslrootcert=/a/ca.crt", "rediss://cache.acme.io?ssl_certfile=/a.pem&ssl_keyfile=/a.key&ssl_keyfile_password=x",
        "mysql://db.acme.io/x?ssl-cert=/a.pem&ssl-key=/a.key",
    ])
    func theFilesOfTheCertificateAreNotUnused(_ text: String) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.missing.contains(.clientCertificate) && note(parsed, contains: "Choose its files") && !note(parsed, contains: "nothing here"))
    }

    @Test func theNoteSaysHowManyThereAre() throws {
        func unused(_ query: String) throws -> [String] { try ConnectionStringParser.parse("mysql2://a:b@h.acme.io/db?\(query)").notes.filter { $0.contains("nothing here") } }
        #expect(try unused("pool=5") == ["One parameter of the text is kept, but does nothing here."])
        #expect(try unused("pool=5&reconnect=1") == ["2 parameters of the text are kept, but do nothing here."])
        #expect(try unused("charset=utf8") == ["This parameter is kept, but does nothing here: “charset”."])
        #expect(try unused("charset=utf8&pool=5") == ["These parameters are kept, but do nothing here: “charset” and another one."])
        // Here they really do nothing.
        #expect(try ConnectionStringParser.parse("postgres://db.acme.io/x?sslcert=/a.crt&sslkey=/a.key&sslcertmode=disable").notes.contains { $0.contains("“sslcert”") && $0.contains("“sslkey”") })
    }

    /// `redis-cli` and `mongosh` say it outside of the address.
    @Test func theTLSOfACommandIsNotLost() throws {
        #expect(try ConnectionStringParser.parse("redis-cli --tls -u redis://default:pw@cache.upstash.io:6379").config.tls.mode == .verifyFull)
        #expect(try ConnectionStringParser.parse("redis-cli -h cache.acme.io -a pw --tls --insecure").config.tls.mode == .require)
        #expect(try ConnectionStringParser.parse("mongosh mongodb://db.acme.io/ --tls").config.tls.mode == .verifyFull)
        #expect(try ConnectionStringParser.parse("mongosh --host db.acme.io --tls --tlsCertificateKeyFile /a.pem").missing == [.clientCertificate])
    }
}
