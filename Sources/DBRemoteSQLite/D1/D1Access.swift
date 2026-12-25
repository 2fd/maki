import DBCore

/// Whether Cloudflare itself refuses the changes of a token (D14).
enum D1Access {
    private struct Poll: Encodable {
        let action = "poll"
        /// Of no import: D1 numbers them from the first change.
        let current_bookmark = "00000000-00000000-00000000-00000000000000000000000000000000"
    }

    /// Asks how an import that does not exist goes. It changes nothing, and Cloudflare only answers to a token that can write, while the
    /// session already knows that this one can read. Asking for an export would tell the same, and it stops the database.
    ///
    /// Any other answer than the refusal of the token proves nothing.
    static func ask(_ service: D1Service, timeout: Duration) async throws -> UserAccess? {
        do {
            let (reply, status, _) = try await service.exchange(.post, "import", body: Poll(), mayWrite: false, timeout: timeout) { try $0.skip() }
            if reply.errors.contains(where: { $0.code == D1Service.Code.forbidden }) { return .readOnly }
            if status < 500, reply.isSuccess || reply.errors.contains(where: { $0.message.localizedCaseInsensitiveContains("not currently importing") }) { return .readWrite }
        } catch DBError.cancelled {
            throw DBError.cancelled
        } catch {}
        return nil
    }

    static func guarantee(_ service: D1Service, timeout: Duration) async throws -> ReadOnlyGuarantee {
        switch try await ask(service, timeout: timeout) {
        case .readOnly: .server(reason: "Cloudflare refuses changes: the token can read D1, and it was refused for what needs D1 Edit.")
        case .readWrite, .administrator: .app(reason: "This app blocks changes, but the token could make them. With a token that only has D1 Read, Cloudflare refuses them too.")
        case nil: .app(reason: "This app blocks changes. It could not check whether the token can make them.")
        }
    }
}
