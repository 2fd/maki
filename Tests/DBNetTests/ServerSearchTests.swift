import DBCore
import DBNet
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct ServerSearchTests {
    /// What happened with each server, in order.
    private final class Log: Sendable {
        private let entries = Mutex<[String]>([])
        var all: [String] { entries.withLock { $0 } }
        func add(_ text: String) { entries.withLock { $0.append(text) } }
    }

    private struct Session: Sendable { let host: String }

    private let log = Log()
    private let servers = ["a", "b", "c"].map { ServerAddress(HostPort(host: $0, port: 5432)) }

    private func search(_ errors: [String: DBError] = [:], _ servers: [ServerAddress]? = nil,
                        check: (Session) async throws -> ServerSearch.Fit = { _ in .good }) async throws -> String {
        let result = try await ServerSearch.connect(to: servers ?? self.servers) { server in
            log.add("open \(server.server.host)")
            if let error = errors[server.server.host] { throw error }
            return Session(host: server.server.host)
        } check: { try await check($0) } close: { log.add("close \($0.host)") }
        #expect(result.session.host == result.server.server.host)
        return result.session.host
    }

    private func failure(_ operation: () async throws -> Any) async -> DBError? {
        do { _ = try await operation() } catch { return error as? DBError }
        return nil
    }

    @Test func takesTheFirstOneThatAnswers() async throws {
        #expect(try await search() == "a")
        #expect(log.all == ["open a"])
        #expect(try await search(["a": .connection("down"), "b": .timeout("slow")]) == "c")
        #expect(try await search(["a": .server(ServerError(message: "the database system is starting up", code: "57P03"))]) == "b")
    }

    /// `target_session_attrs=read-write`
    @Test func goesOnWhenAServerDoesNotFit() async throws {
        #expect(try await search { $0.host == "c" ? .good : .wrong("It is read-only.") } == "c")
        #expect(log.all == ["open a", "close a", "open b", "close b", "open c"])
    }

    /// `target_session_attrs=prefer-standby`
    @Test func keepsALastResort() async throws {
        #expect(try await search { $0.host == "b" ? .good : .lastResort } == "b")
        #expect(log.all == ["open a", "open b", "close a"])
        #expect(try await search { _ in .lastResort } == "a")
        #expect(log.all.suffix(5) == ["open a", "open b", "close b", "open c", "close c"])
    }

    /// The next server could lock the user out, or hide that somebody is in the middle.
    @Test(arguments: [DBError.authentication("wrong password"), .tls("another certificate"), .server(ServerError(message: "no database", code: "3D000")), .cancelled])
    func stopsWhenTheProblemIsNotTheServer(error: DBError) async {
        #expect(await failure { try await search(["b": error]) { _ in .lastResort } } == error)
        #expect(log.all == ["open a", "open b", "close a"])
    }

    @Test func aCheckThatFailsClosesTheSession() async throws {
        #expect(try await search { if $0.host == "a" { throw DBError.connection("lost") }; return .good } == "b")
        #expect(await failure { try await search { _ in throw DBError.authentication("no") } } == .authentication("no"))
        #expect(log.all == ["open a", "close a", "open b", "open a", "close a"])
    }

    @Test func saysWhatHappenedWithAll() async {
        #expect(await failure { try await search(["a": .connection("Nothing there."), "b": .timeout("Slow.")]) { _ in .wrong("It is read-only.") } }
            == .connection("None of the servers can be used. a:5432: Nothing there. b:5432: Slow. c:5432: It is read-only."))
        #expect(await failure { try await search(["a": .timeout("Slow.")], [servers[0]]) } == .timeout("Slow."))
        #expect(await failure { try await search([:], []) } == .connection("The connection has no host."))
        let many = (0..<50).map { ServerAddress(HostPort(host: "h\($0)", port: 1)) }
        let error = await failure { try await search([:], many) { _ in .wrong("No.") } }
        #expect(error?.localizedDescription.hasSuffix("h3:1: No. There are 46 more.") == true)
    }

    @Test func cancellingStopsTheSearch() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await search()
        }
        #expect(await failure { try await task.value } == .cancelled)
        #expect(log.all.isEmpty)
    }

    // MARK: hostaddr and connect_timeout

    @Test func connectsToTheAddressAndChecksTheName() async throws {
        let certificates = try TestCertificates.shared.get()
        let server = try await TestServer(identity: certificates.identity(.valid)) { peer, _ in try await peer.echo() }
        let tls = TLSConfig(mode: .verifyFull, caCertificatePath: certificates.authority)
        let named = HostPort(host: TestCertificates.host, port: server.port)
        let address = try #require(ServerAddress.list([named], hostaddr: "127.0.0.1").first)
        #expect(address.endpoint == HostPort(host: "127.0.0.1", port: server.port) && address.description == named.description)
        #expect(try await ByteStream.connect(to: address.endpoint, tls: tls, tlsServerName: address.server.host).isEncrypted)
        #expect(await failure { try await ByteStream.connect(to: address.endpoint, tls: tls, tlsServerName: "other.example.org") } != nil)
    }

    @Test func pairsAddressesWithServers() throws {
        let two = Array(servers.prefix(2)).map(\.server)
        #expect(try ServerAddress.list(two, hostaddr: nil).map(\.address) == [nil, nil])
        #expect(try ServerAddress.list(two, hostaddr: "").map(\.address) == [nil, nil])
        #expect(try ServerAddress.list(two, hostaddr: "10.0.0.1, ::1").map(\.address) == ["10.0.0.1", "::1"])
        #expect(try ServerAddress.list(two, hostaddr: ",10.0.0.2").map(\.address) == [nil, "10.0.0.2"])
        for bad in ["10.0.0.1", "10.0.0.1,10.0.0.2,10.0.0.3", "db.example.com,10.0.0.1", "10.0.0.1;10.0.0.2"] {
            #expect(throws: DBError.self) { try ServerAddress.list(two, hostaddr: bad) }
        }
        #expect(throws: DBError.self, "a socket is of this Mac, and the address can be of another one") {
            try ServerAddress.list([HostPort(host: "/tmp", port: 5432)], hostaddr: "203.0.113.6")
        }
    }

    @Test(arguments: [("10", Duration.seconds(10)), (" 2 ", .seconds(2)), ("0", .seconds(600)), ("-1", .seconds(600)), ("99999999999", .seconds(600)),
                      ("9999999999999999999999", nil), ("1.5", nil), ("soon", nil), ("", nil), (nil, nil)] as [(String?, Duration?)])
    func readsSeconds(text: String?, expected: Duration?) {
        #expect(ConnectTimeout.parse(text) == expected)
    }
}
