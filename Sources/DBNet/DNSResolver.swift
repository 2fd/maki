import DBCore
import Dispatch
import Foundation
import Synchronization
import dnssd

public struct SRVRecord: Sendable, Hashable {
    public var priority: Int
    public var weight: Int
    public var port: Int
    /// Host name without the final dot.
    public var target: String
    public init(priority: Int, weight: Int, port: Int, target: String) {
        self.priority = priority
        self.weight = weight
        self.port = port
        self.target = target
    }
}

/// Record types that `getaddrinfo` cannot look up, through the system resolver (CON-8).
public enum DNSResolver {
    /// `name` is the full record name, e.g. `_mongodb._tcp.cluster0.example.net`. Empty when there are no records.
    public static func srv(_ name: String, timeout: Duration = .seconds(10)) async throws -> [SRVRecord] {
        // The root as target means that the service is not offered (RFC 2782).
        try await records(of: name, type: kDNSServiceType_SRV, timeout).map { data in
            guard let record = DNSRecordData.srv(data) else { throw malformed(name) }
            return record
        }.filter { !$0.target.isEmpty }
    }

    /// One text for each record, with its strings joined. Empty when there are no records.
    public static func txt(_ name: String, timeout: Duration = .seconds(10)) async throws -> [String] {
        try await records(of: name, type: kDNSServiceType_TXT, timeout).map { data in
            guard let text = DNSRecordData.txt(data) else { throw malformed(name) }
            return text
        }
    }

    private static func malformed(_ name: String) -> DBError { .protocolViolation("The DNS answer for “\(name)” is malformed.") }

    private static func records(of name: String, type: Int, _ timeout: Duration) async throws -> [Data] {
        guard (1...1009).contains(name.utf8.count), !name.utf8.contains(0) else { throw DBError.connection("“\(name)” is not a valid DNS name.") }
        let query = DNSQuery(name: name, type: UInt16(type))
        return try await withTimeout(timeout, "The DNS server did not answer for “\(name)” in time.") { try await query.run() }
    }
}

/// One `DNSServiceQueryRecord`. The C object is created, called back and released on `queue`.
private final class DNSQuery: Sendable {
    private struct State {
        var service: DNSServiceRef?
        var answers: [Data] = []
    }

    private static let maximumRecords = 512
    private let name: String
    private let type: UInt16
    private let queue = DispatchQueue(label: "Maki.DNSQuery")
    private let state = Mutex(State())
    private let result = OneShot<[Data]>()

    init(name: String, type: UInt16) {
        self.name = name
        self.type = type
    }

    func run() async throws -> [Data] {
        queue.async { self.start() }
        // The callback has an unretained pointer to this object; the closure keeps it alive until no more calls can come.
        defer { queue.async { self.stop() } }
        return try await result.value()
    }

    private func start() {
        // Intermediate results include "no such record", which otherwise would only show up as a timeout.
        let flags = DNSServiceFlags(kDNSServiceFlagsReturnIntermediates)
        let error = state.withLock { state in
            let context = Unmanaged.passUnretained(self).toOpaque()
            let callback: DNSServiceQueryRecordReply = { _, flags, _, error, _, type, _, length, bytes, _, context in
                guard let context else { return }
                let data = bytes.map { Data(bytes: $0, count: Int(length)) } ?? Data()
                Unmanaged<DNSQuery>.fromOpaque(context).takeUnretainedValue().received(data, type: type, flags: flags, error: error)
            }
            let error = DNSServiceQueryRecord(&state.service, flags, 0, name, type, UInt16(kDNSServiceClass_IN), callback, context)
            guard error == kDNSServiceErr_NoError, let service = state.service else { return error }
            return DNSServiceSetDispatchQueue(service, queue)
        }
        if error != kDNSServiceErr_NoError { fail(error) }
    }

    private func received(_ data: Data, type: UInt16, flags: DNSServiceFlags, error: DNSServiceErrorType) {
        switch Int(error) {
        case kDNSServiceErr_NoError, kDNSServiceErr_NoSuchRecord, kDNSServiceErr_NoSuchName: break
        default: return fail(error)
        }
        let isFound = error == kDNSServiceErr_NoError
        let answers = state.withLock { state in
            // Intermediate CNAME records arrive here too.
            let isWanted = isFound && type == self.type && flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0
            if isWanted, state.answers.count < Self.maximumRecords { state.answers.append(data) }
            return state.answers
        }
        let isLast = flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0
        if !isFound || (isLast && !answers.isEmpty) { result.resolve(.success(answers)) }
    }

    private func fail(_ error: DNSServiceErrorType) {
        result.resolve(.failure(.connection("The DNS lookup of “\(name)” failed (error \(error)).")))
    }

    private func stop() {
        state.withLock { state in
            if let service = state.service { DNSServiceRefDeallocate(service) }
            state.service = nil
        }
    }
}

/// Wire format of the record data (RFC 1035, RFC 2782). Every length comes from the network.
enum DNSRecordData {
    static func srv(_ data: Data) -> SRVRecord? {
        let bytes = [UInt8](data)
        guard bytes.count >= 7, let target = hostName(bytes[6...]) else { return nil }
        func number(at index: Int) -> Int { Int(bytes[index]) << 8 | Int(bytes[index + 1]) }
        return SRVRecord(priority: number(at: 0), weight: number(at: 2), port: number(at: 4), target: target)
    }

    static func txt(_ data: Data) -> String? {
        var rest = [UInt8](data)[...], text: [UInt8] = []
        while let length = rest.popFirst().map(Int.init) {
            guard rest.count >= length else { return nil }
            text += rest.prefix(length)
            rest = rest.dropFirst(length)
        }
        return String(validating: text, as: UTF8.self)
    }

    /// The resolver expands compressed names, so a compression pointer (a length over 63) is an error.
    /// Only letters, digits, `-` and `_` may be in a host name; anything else could be read as something different later.
    private static func hostName(_ bytes: ArraySlice<UInt8>) -> String? {
        guard bytes.count <= 255 else { return nil }
        var rest = bytes, labels: [String] = []
        while let length = rest.popFirst().map(Int.init) {
            if length == 0 { return rest.isEmpty ? labels.joined(separator: ".") : nil }
            guard length <= 63, rest.count >= length else { return nil }
            let label = rest.prefix(length)
            guard label.allSatisfy({ ($0 | 0x20) >= 0x61 && ($0 | 0x20) <= 0x7A || (0x30...0x39).contains($0) || $0 == 0x2D || $0 == 0x5F })
            else { return nil }
            labels.append(String(decoding: label, as: UTF8.self))
            rest = rest.dropFirst(length)
        }
        return nil
    }
}
