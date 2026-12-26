import DBCore
import Foundation

/// Why there is no update. The messages never have text that came from the server.
public enum UpdateError: Error, Sendable, Hashable {
    case offline
    /// Neither the name of the server nor the reason of macOS says more to the user.
    case connectionFailed
    case unexpectedAnswer(status: Int)
    case tooManyRequests
    /// A redirect to a host that is not of GitHub, or without encryption.
    case strangeAddress
    case tooLong
    case unreadableList
    case damagedDownload
    case unreadableImage
    case noAppInImage
    /// The disk image or the app has no signature that this app accepts.
    case notTrusted
    /// It was signed, and then something in it changed.
    case modified
    case wrongVersion
    case notNewer
    case incomplete
    case needsNewerSystem(String)
    case notReplaced(String)
    /// The new one failed, and the old one could not go back to its place.
    case notRestored(path: String)
    case notOpened
    case file(String)
}

extension UpdateError: LocalizedError {
    public var errorDescription: String? {
        let app = AppIdentity.appName
        return switch self {
        case .offline: "This Mac is not connected to the internet."
        case .connectionFailed: "The connection with GitHub failed."
        case .unexpectedAnswer(let status): "GitHub answered with an error (\(status))."
        case .tooManyRequests: "GitHub does not accept more requests from this network for now. Try again in an hour."
        case .strangeAddress: "The download was sent to an address that does not belong to GitHub, so it was stopped."
        case .tooLong: "GitHub answered with more data than expected, so it was stopped."
        case .unreadableList: "The list of releases could not be read."
        case .damagedDownload: "The download is incomplete or damaged."
        case .unreadableImage: "The downloaded disk image could not be opened."
        case .noAppInImage: "The downloaded disk image does not have \(app)."
        case .notTrusted: "The download was not signed by the developer of the \(app) that you have, or Apple did not notarize it. Don’t install it by hand either."
        case .modified: "The download was modified after it was signed. Don’t install it by hand either."
        case .wrongVersion: "The download has another version than the one that was announced."
        case .notNewer: "The download is not newer than the \(app) that you have."
        case .incomplete: "The download does not have everything that \(app) needs."
        case .needsNewerSystem(let version): "The new version needs macOS \(version) or later."
        case .notReplaced(let reason): "\(app) could not be replaced. \(reason)"
        case .notRestored(let path): "The new version failed, and the one that you had could not go back to its place. It is in \(path)."
        case .notOpened: "macOS did not open the new version."
        case .file(let reason): reason
        }
    }

    /// For what the system throws.
    static func wrap(_ error: any Error) -> UpdateError {
        if let error = error as? UpdateError { return error }
        return .file(error.localizedDescription)
    }
}
