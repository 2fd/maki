import DBCore
import DBLanguage

extension MongoSession {
    public func userAccess() async throws -> UserAccess? { try await connectionStatus().flatMap(UserPrivileges.access) }

    /// Agents get the structure without this.
    func privileges(on name: String, in database: String) async throws -> TablePrivileges? {
        guard case .interactive = purpose else { return nil }
        return try await connectionStatus().flatMap { UserPrivileges.table(name, in: database, $0) }
    }

    /// `nil` when the server does not answer that, as some compatible ones.
    private func connectionStatus() async throws -> MongoDocument? {
        try await link.run(timeout: Self.metadataTimeout) { operation in
            do {
                return try await operation.call(["connectionStatus": 1, "showPrivileges": true], database: "admin", .first, .harmless)
            } catch is ServerFailure {
                return nil
            }
        }
    }
}
