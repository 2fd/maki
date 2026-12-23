import DBCore
import Foundation
import Testing

/// Everything that the Connect button of Atlas gives, and the servers that speak its protocol (ATL-1, ATL-5).
@Suite("Pasted connections: MongoDB")
struct ConnectionPasteMongoTests {
    static let srv = "cluster0.ab1cd.mongodb.net"

    @Test(arguments: [
        Expected("mongodb://ana:pw@xyz456-shard-00-00.ab123.mongodb.net:27017,xyz456-shard-00-01.ab123.mongodb.net:27017/?ssl=true&replicaSet=atlas-uiq444-shard-0&authSource=admin&retryWrites=true&w=majority",
                 .mongodb, "xyz456-shard-00-00.ab123.mongodb.net:27017", "xyz456-shard-00-01.ab123.mongodb.net:27017", user: "ana", password: "pw", tls: .verifyFull,
                 options: ["replicaSet": "atlas-uiq444-shard-0", "authSource": "admin", "retryWrites": "true", "w": "majority"]),
        Expected("mongodb+srv://ana:pw@xyx456-pri.ab123.mongodb.net/", .mongodb, "xyx456-pri.ab123.mongodb.net:27017", user: "ana", password: "pw", tls: .verifyFull, usesSRV: true),
        Expected("mongodb://ana:pw@pl-0-us-east-1.k45tj.mongodb.net:1024,pl-0-us-east-1.k45tj.mongodb.net:1025/?ssl=true&authSource=admin&replicaSet=Cluster0-shard-0-shard-0", .mongodb,
                 "pl-0-us-east-1.k45tj.mongodb.net:1024", "pl-0-us-east-1.k45tj.mongodb.net:1025", user: "ana", password: "pw", tls: .verifyFull,
                 options: ["authSource": "admin", "replicaSet": "Cluster0-shard-0-shard-0"]),
        Expected("mongodb+srv://User1:pw@cluster0-pl-0-lb.oq123.mongodb.net/?loadBalanced=true", .mongodb, "cluster0-pl-0-lb.oq123.mongodb.net:27017", user: "User1", password: "pw",
                 tls: .verifyFull, options: ["loadBalanced": "true"], usesSRV: true),
        Expected("mongodb+srv://foo-ab123.azure.mongodb.net/test?retryWrites=true", .mongodb, "foo-ab123.azure.mongodb.net:27017", database: "test", tls: .verifyFull,
                 options: ["retryWrites": "true"], usesSRV: true),
        Expected("mongodb://ana:pw@myinstance-abcde.a.query.mongodb.net/VirtualDatabase0?ssl=true&authSource=admin", .mongodb, "myinstance-abcde.a.query.mongodb.net:27017", user: "ana",
                 password: "pw", database: "VirtualDatabase0", tls: .verifyFull, options: ["authSource": "admin"]),
        Expected("jdbc:mongodb://myinstance-abcde.a.query.mongodb.net/VirtualDatabase0?ssl=true&authSource=admin", .mongodb, "myinstance-abcde.a.query.mongodb.net:27017",
                 database: "VirtualDatabase0", tls: .verifyFull, options: ["authSource": "admin"]),
        Expected("jdbc:mongodb+srv://\(srv)/sales?ssl=true&authSource=admin", .mongodb, "\(srv):27017", database: "sales", tls: .verifyFull, options: ["authSource": "admin"], usesSRV: true),
        Expected("mongodb://127.0.0.1:27017/?directConnection=true", .mongodb, "127.0.0.1:27017", tls: .disable, options: ["directConnection": "true"]),
        Expected("mongodb://ana:pw@mycluster.cluster-abc123.us-east-1.docdb.amazonaws.com:27017/?tls=true&tlsCAFile=/Users/ana/global-bundle.pem&replicaSet=rs0&readPreference=secondaryPreferred&retryWrites=false",
                 .mongodb, "mycluster.cluster-abc123.us-east-1.docdb.amazonaws.com:27017", user: "ana", password: "pw", tls: .verifyFull,
                 options: ["replicaSet": "rs0", "readPreference": "secondaryPreferred", "retryWrites": "false"]),
        Expected("mongodb://contoso123:abcDEF123==@contoso123.mongo.cosmos.azure.com:10255/?ssl=true&replicaSet=globaldb&retrywrites=false&maxIdleTimeMS=120000&appName=@contoso123@", .mongodb,
                 "contoso123.mongo.cosmos.azure.com:10255", user: "contoso123", password: "abcDEF123==", tls: .verifyFull,
                 options: ["replicaSet": "globaldb", "retrywrites": "false", "maxIdleTimeMS": "120000", "appName": "@contoso123@"]),
        Expected("mongodb+srv://ana:pw@mycluster.global.mongocluster.cosmos.azure.com/?tls=true&authMechanism=SCRAM-SHA-256&retrywrites=false&maxIdleTimeMS=120000", .mongodb,
                 "mycluster.global.mongocluster.cosmos.azure.com:27017", user: "ana", password: "pw", tls: .verifyFull,
                 options: ["authMechanism": "SCRAM-SHA-256", "retrywrites": "false", "maxIdleTimeMS": "120000"], usesSRV: true),
        Expected("mongodb://ana:pw@f116f93a-519c-208a-9a72-3ef6c9a1f081.nam5.firestore.goog:443/mydb?loadBalanced=true&authMechanism=SCRAM-SHA-256&tls=true&retryWrites=false", .mongodb,
                 "f116f93a-519c-208a-9a72-3ef6c9a1f081.nam5.firestore.goog:443", user: "ana", password: "pw", database: "mydb", tls: .verifyFull,
                 options: ["loadBalanced": "true", "authMechanism": "SCRAM-SHA-256", "retryWrites": "false"]),
        // Atlas has no port without TLS, whatever is missing in the text.
        Expected("mongodb://ana:pw@xyz456-shard-00-00.ab123.mongodb.net/", .mongodb, "xyz456-shard-00-00.ab123.mongodb.net:27017", user: "ana", password: "pw", tls: .verifyFull),
    ])
    func samplesOfThePanels(_ expected: Expected) throws {
        let parsed = try expected.check()
        #expect(parsed.missing.isEmpty && parsed.config.parameterProblems.isEmpty)
    }

    // MARK: Commands

    @Test(arguments: [
        Expected("mongosh \"mongodb+srv://\(srv)/myFirstDatabase\" --apiVersion 1 --username ana --password hunter2", .mongodb, "\(srv):27017", user: "ana", password: "hunter2",
                 database: "myFirstDatabase", tls: .verifyFull, usesSRV: true),
        Expected("mongosh --username ana --password hunter2 --apiVersion 1 \"mongodb+srv://\(srv)/myFirstDatabase\"", .mongodb, "\(srv):27017", user: "ana", password: "hunter2",
                 database: "myFirstDatabase", tls: .verifyFull, usesSRV: true),
        Expected("mongosh --tls --host mycluster.cluster-abc123.us-east-1.docdb.amazonaws.com:27017 --tlsCAFile /Users/ana/global-bundle.pem --username ana --password hunter2 --retryWrites false", .mongodb,
                 "mycluster.cluster-abc123.us-east-1.docdb.amazonaws.com:27017", user: "ana", password: "hunter2", tls: .verifyFull, options: ["retryWrites": "false"]),
        Expected("mongosh \"mongodb+srv://\(srv)/test?authSource=%24external\" --authenticationMechanism PLAIN --username cn=rob,cn=Users,dc=example,dc=com --password hunter2", .mongodb, "\(srv):27017",
                 user: "cn=rob,cn=Users,dc=example,dc=com", password: "hunter2", database: "test", tls: .verifyFull, options: ["authSource": "$external", "authMechanism": "PLAIN"], usesSRV: true),
        Expected("mongodump --uri=\"mongodb+srv://ana:hunter2@\(srv)/shop\" --archive=/tmp/x.archive --gzip", .mongodb, "\(srv):27017", user: "ana", password: "hunter2", database: "shop",
                 tls: .verifyFull, usesSRV: true),
        Expected("mongorestore --uri mongodb+srv://ana@\(srv) --password hunter2 dump/", .mongodb, "\(srv):27017", user: "ana", password: "hunter2", tls: .verifyFull, usesSRV: true),
        Expected("mongodump --host rs0/a.acme.io:27017,b.acme.io:27018 --ssl --username ana --password hunter2 --authenticationDatabase admin --db shop --out /tmp/dump", .mongodb,
                 "a.acme.io:27017", "b.acme.io:27018", user: "ana", password: "hunter2", database: "shop", tls: .verifyFull, options: ["replicaSet": "rs0", "authSource": "admin"]),
        Expected("mongosh db.acme.io:27018/shop -u ana -p hunter2 --quiet --tlsAllowInvalidHostnames --tls", .mongodb, "db.acme.io:27018", user: "ana", password: "hunter2", database: "shop",
                 tls: .verifyCA),
        Expected("mongosh shop", .mongodb, "localhost:27017", database: "shop", tls: .disable),
        Expected("mongosh --host db.acme.io --port 27018", .mongodb, "db.acme.io:27018", tls: .disable),
        Expected("mongosh \\\n  \"mongodb+srv://\(srv)/\" \\\n  --username ana \\\n  --password hunter2", .mongodb, "\(srv):27017", user: "ana", password: "hunter2", tls: .verifyFull, usesSRV: true),
    ])
    func commands(_ expected: Expected) throws {
        let parsed = try expected.check()
        #expect(parsed.missing.isEmpty && !parsed.notes.joined().contains("hunter2"))
    }

    @Test func commandsWithoutThePasswordAskForIt() throws {
        for text in ["mongosh \"mongodb+srv://\(Self.srv)/myFirstDatabase\" --apiVersion 1 --username ana", "mongosh \"mongodb+srv://\(Self.srv)/\" --apiVersion 1 --username ana --password",
                     "mongosh \"mongodb+srv://\(Self.srv)/\" --apiVersion 1 --username ana --password <db_password>", "mongodump --uri mongodb+srv://ana@\(Self.srv)"] {
            let parsed = try ConnectionStringParser.parse(text)
            #expect(parsed.config.username == "ana" && parsed.config.password == nil && parsed.missing == [.password], "\(text)")
        }
        #expect(try ConnectionStringParser.parse("mongosh \"mongodb+srv://\(Self.srv)/\" --username <db_username>").missing == [.username])
    }

    @Test func thePlaceholdersOfAtlas() throws {
        let parsed = try ConnectionStringParser.parse("mongodb+srv://<db_username>:<db_password>@\(Self.srv)/?retryWrites=true&w=majority&appName=Cluster0")
        #expect(parsed.config.username == nil && parsed.config.password == nil && parsed.missing == [.username, .password])
        #expect(parsed.config.primaryHost?.host == Self.srv)
        let cluster = try ConnectionStringParser.parse("mongodb+srv://<db_username>:<db_password>@<clusterName>.mongodb.net/<dbname>?retryWrites=true&w=majority")
        #expect(cluster.missing == [.username, .password, .host, .database] && cluster.config.problem == .missingHost)
    }

    // MARK: Tags

    @Test func tagsOfReadPreferenceKeepTheirOrder() throws {
        let text = "mongodb+srv://ana:pw@foo-q8x1v.mongodb.net/test?readPreference=secondary&readPreferenceTags=nodeType:ANALYTICS,region:EU&readPreferenceTags=region:US&readPreferenceTags=&readConcernLevel=local"
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.readPreferenceTagSets == ["nodeType:ANALYTICS,region:EU", "region:US", ""])
        #expect(!note(parsed, contains: "more than once"))
        let copy = ConnectionStringFormatter.string(from: parsed.config, includePassword: true)
        #expect(copy.contains("readPreferenceTags=nodeType:ANALYTICS,region:EU&readPreferenceTags=region:US&readPreferenceTags="))
        #expect(try ConnectionStringParser.parse(copy).config.options == parsed.config.options)
        #expect(try ConnectionStringParser.parse("mongodb://db.acme.io").config.readPreferenceTagSets.isEmpty)
    }

    // MARK: Certificates and other logins

    @Test func certificatesHaveToBeChosen() throws {
        for text in ["mongodb+srv://\(Self.srv)/?authSource=%24external&authMechanism=MONGODB-X509&tls=true&tlsCertificateKeyFile=/Users/ana/X509-cert.pem",
                     "mongosh \"mongodb+srv://\(Self.srv)/?authSource=%24external&authMechanism=MONGODB-X509\" --tls --tlsCertificateKeyFile /Users/ana/X509-cert.pem"] {
            let parsed = try ConnectionStringParser.parse(text)
            #expect(parsed.missing == [.clientCertificate] && parsed.config.clientCertificateFiles?.certificate == "/Users/ana/X509-cert.pem")
            #expect(parsed.config.parameterProblems.map(\.parameter) == ["tlsCertificateKeyFile"])
        }
        #expect(try ConnectionStringParser.parse("mongodb+srv://\(Self.srv)/?authMechanism=MONGODB-X509").missing == [.clientCertificate])
    }

    @Test(arguments: [
        ("mongosh \"mongodb+srv://\(srv)/\" --authenticationMechanism MONGODB-OIDC", "Single sign-on"),
        ("mongodb+srv://11111111-2222-3333-4444-555555555555@mycluster.global.mongocluster.cosmos.azure.com/?tls=true&authMechanism=MONGODB-OIDC", "Single sign-on"),
        ("mongosh \"mongodb+srv://\(srv)/test?authSource=%24external&authMechanism=MONGODB-AWS\" --username AKIAEXAMPLE --password hunter2", "AWS IAM"),
        ("mongodb+srv://AKIAEXAMPLE:hunter2@cluster0.example.com/testdb?authSource=$external&authMechanism=MONGODB-AWS&authMechanismProperties=AWS_SESSION_TOKEN:hunter2", "AWS IAM"),
        ("mongosh \"mongodb+srv://\(srv)/\" --awsIamSessionToken hunter2 --username AKIAEXAMPLE --password hunter2", "AWS IAM"),
        ("mongodb://ana@db.acme.io/?authMechanism=GSSAPI", "Kerberos"),
        ("mongosh \"mongodb://atlas-stream-65a1b2c3d4e5f6-abcde.virginia-usa.a.query.mongodb.net/\" --tls --authenticationDatabase admin --username ana", "Stream Processing"),
    ])
    func otherLoginsAreExplained(_ text: String, _ reason: String) {
        let message = refusal(text)
        #expect(message.contains(reason) && !message.contains("hunter2") && !message.contains("AKIA"), "\(message)")
    }
}
