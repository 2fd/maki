import DBCore

extension Error {
    var isCancellation: Bool { self is CancellationError || self as? DBError == .cancelled }
}
