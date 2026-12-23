import DBLanguage

/// What a copy lacks and nobody would notice by looking at it. It goes in the header of the archive, so that whoever restores it finds out
/// too and not only who made it. `mongorestore` ignores the fields of the header that it does not know.
///
/// The file keeps subjects and names, and never sentences: the ones that a user reads before a restore are always the ones of this app.
struct Omissions: Sendable, Hashable {
    enum Subject: String, Sendable, CaseIterable {
        /// Collections that the server did not mention to this user, so nobody knows their names.
        case hidden
        case unreadable, unreadableSeries, undefined, oversized
        case searchIndexes, unknownSearchIndexes, shardKeys, unknownShardKeys
        case users, unknownUsers

        var hasNames: Bool { self != .hidden && self != .users && self != .unknownUsers }
        /// Maybe nothing is missing.
        var isDoubt: Bool { [.hidden, .unknownSearchIndexes, .unknownShardKeys, .unknownUsers].contains(self) }
    }

    private static let field = "left_out"
    /// The header has to stay far from the largest document that a reader takes.
    private static let maximumNames = 1000

    private var names: [Subject: [String]] = [:]

    init() {}

    /// Reads them from a file, which can say anything.
    init(header: MongoDocument) {
        guard let details = header[Self.field]?.documentValue else { return }
        for subject in Subject.allCases {
            guard let list = details[subject.rawValue]?.arrayValue else { continue }
            let known = subject.hasNames ? list.prefix(Self.maximumNames).compactMap(\.stringValue).filter { (1...255).contains($0.utf8.count) } : []
            if !known.isEmpty || !subject.hasNames { names[subject] = known }
        }
    }

    mutating func add(_ subject: Subject) { names[subject, default: []] += [] }
    mutating func add(_ subject: Subject, _ name: String) { names[subject, default: []].append(name) }

    /// Adds them to the header of an archive.
    func complete(_ header: inout MongoDocument) {
        guard !names.isEmpty else { return }
        header[Self.field] = .document(MongoDocument(Subject.allCases.compactMap { subject in
            names[subject].map { .init(key: subject.rawValue, value: .array($0.prefix(Self.maximumNames).map(MongoValue.string))) }
        }))
    }

    /// For whoever makes the copy, and whoever decides whether to restore it.
    var warnings: [String] { warnings { _ in true } }
    /// For the result of a restore, where the doubts about another database are of no use.
    var knownWarnings: [String] { warnings { !$0.isDoubt } }

    private func warnings(_ isWanted: (Subject) -> Bool) -> [String] {
        Subject.allCases.filter(isWanted).compactMap { subject in names[subject].map { Self.warning(subject, quotedList($0)) } }
    }

    /// The same for who made the copy and for who restores it.
    private static func warning(_ subject: Subject, _ names: String) -> String {
        switch subject {
        case .hidden: "The user who made the copy can only see the collections that it may read. If the database has others, they are not in the copy."
        case .unreadable: "Not in the copy, because the user who made it cannot read their documents: \(names)."
        case .unreadableSeries: "Not in the copy, because the user who made it cannot read their documents, which for a time series needs the role “backup”: \(names)."
        case .undefined: "Not in the copy, because the user who made it cannot read how they are defined: \(names)."
        case .oversized: "The definitions of \(names) are not in the copy: they are too large or too complex to be read again."
        case .searchIndexes: "The copy does not have the search indexes of \(names): this format has no place for them."
        case .unknownSearchIndexes: "The copy may lack search indexes of \(names): the user who made it could not list them."
        case .shardKeys: "The copy does not have the shard keys of \(names): this format has no place for them. A collection that a restore creates is in one shard. "
            + "To distribute it, shard it with the same key while it is empty, and restore without replacing what exists."
        case .unknownShardKeys: "The copy does not have shard keys, and the user who made it could not check whether \(names) had one."
        case .users: "Users and roles are not in the copy."
        case .unknownUsers: "Users and roles are never in the copy, and the user who made it could not check whether the database has any."
        }
    }
}
