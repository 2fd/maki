import DBCore
import DBNet
import Foundation

/// Asks the server for TLS before the startup message.
struct SSLRequestPrelude: StartTLSPrelude {
    var initialBytes: Data { FrontendMessage.sslRequest }

    func consume(_ received: inout Data) -> StartTLSStep {
        switch received.popFirst().map(Unicode.Scalar.init) {
        case "S": .upgrade(sending: Data(), captured: Data())
        case "N": .refused
        case nil: .needMore
        // Usually an ErrorResponse. Its text must not be shown, because nothing proves who wrote it (CVE-2024-10977).
        default: .failed("The server answered the TLS request with an error. It may be out of connections, or not be PostgreSQL.")
        }
    }
}
