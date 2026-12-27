import DBCore
import DBStore
import Foundation
import Observation

/// One use of the connection form: a new connection, or changes to a saved one.
@MainActor @Observable
public final class ConnectionFormModel: Identifiable {
    enum Test: Hashable {
        case idle, running
        case succeeded(ServerReport)
        case failed(FailureText)
    }

    /// What happened with the last connection string, or with the last file that took its place.
    enum Paste: Hashable {
        case none
        /// Notes of the parser, for the user to check.
        case applied(notes: [String])
        case failed(String)
    }

    var fields: ConnectionFields {
        didSet {
            refusals = [:]
            if showsProblems { fieldProblems = fields.problems(among: otherAliases) }
            if let tested, tested != fields.tested { cancelTest() }
        }
    }
    /// Text in the field for connection strings. It may hold a password: it is emptied as soon as it was read.
    private(set) var pasteText = ""
    /// False hides text that was pasted but could not be read.
    var isPasteTextVisible = true
    private(set) var paste = Paste.none
    /// What `paste` is about, in the middle of a sentence.
    private(set) var pasteSource = "the connection string"
    /// All the databases of a file that has several, and the one in the form.
    private(set) var alternatives: [ConnectionConfig] = []
    private(set) var alternative = 0
    private(set) var isSaving = false
    /// Why the last save did not work.
    private(set) var saveFailure: FailureText?
    /// Set to move the focus. The view sets it back to `nil`.
    var focusRequest: FormField?
    var visibleSecrets: Set<FormField> = []

    /// `nil` for a new connection.
    let original: ConnectionConfig?

    private var showsProblems = false
    /// Empty until the user tries to test or save, so that nothing complains about a form that is still being filled in.
    private var fieldProblems: [FormField: String] = [:]
    /// Why the last file that the user chose for a field was not taken.
    private var refusals: [FormField: String] = [:]
    /// What the text left out or had to be filled in (SVC-3).
    private var missing: Set<FormField> = []
    private var test = Test.idle
    @ObservationIgnored private var tested: ConnectionFields.Tested?
    @ObservationIgnored private var testTask: Task<Void, Never>?
    @ObservationIgnored private var pastedName: String?
    @ObservationIgnored private let connectionID: UUID
    @ObservationIgnored private let repository: ConnectionRepository
    @ObservationIgnored private let sessions: any SessionProviding
    @ObservationIgnored private let clipboard: Clipboard
    @ObservationIgnored private let onFinish: @MainActor (_ saved: ConnectionConfig?, _ opens: Bool) -> Void

    /// - Parameter onFinish: called once, with `nil` when the user cancels.
    init(editing original: ConnectionConfig? = nil, repository: ConnectionRepository, sessions: any SessionProviding, clipboard: Clipboard,
         onFinish: @escaping @MainActor (_ saved: ConnectionConfig?, _ opens: Bool) -> Void) {
        self.original = original
        self.repository = repository
        self.sessions = sessions
        self.clipboard = clipboard
        self.onFinish = onFinish
        connectionID = original?.id ?? UUID()
        fields = original.map(ConnectionFields.init) ?? ConnectionFields()
        focusRequest = original == nil ? .connectionString : .name
    }

    // MARK: What the form shows

    var isNew: Bool { original == nil }
    var kind: ServiceKind { fields.server.kind }
    var groups: [String] { repository.groups }
    var effectiveAlias: String { fields.effectiveAlias(among: otherAliases) }
    var problems: [FormField: String] { refusals.merging(fieldProblems) { refusal, _ in refusal } }
    /// Fields that the pasted text left empty, until the user fills them in.
    var missingFields: Set<FormField> { missing.filter(fields.server.isEmpty) }
    var testState: Test { test }
    /// The user will have to confirm it with Touch ID on save (SEC-2).
    var raisesAgentAccess: Bool { agentAccess.exceeds(original?.agentAccess ?? .readOnly) }
    /// So does suggesting to approve for longer (APR-9).
    var raisesDuration: Bool { duration > original?.approvalDuration ?? standardDuration }
    /// The one of the settings, for the connections that do not say it.
    var standardDuration: ApprovalDuration { repository.standardDuration() }
    var duration: ApprovalDuration { fields.approvalDuration ?? standardDuration }
    /// Only what asks can be approved for a while.
    var hasDuration: Bool { agentAccess.canAsk && kind != .bigquery }
    /// Why the user cannot change anything here, so agents cannot either (MODE-8).
    enum ReadOnlyReason: Hashable {
        case safeMode, file
        /// The last test found it. Agents with a login of their own are another user.
        case login
    }

    var readOnlyReason: ReadOnlyReason? {
        if fields.effectiveSafeMode == .readOnly { return .safeMode }
        if kind == .sqlite, fields.server.file.isReadOnly || fields.server.file.isImmutable { return .file }
        if case .succeeded(let report) = test, report.access == .readOnly, !fields.hasAgentLogin { return .login }
        return nil
    }

    /// What is saved. `fields` keeps what the user chose, which comes back if the reason goes away before that.
    var agentAccess: AgentAccess {
        get {
            var access = fields.agentAccess
            if readOnlyReason != nil { access[.update] = .deny }
            return access
        }
        set { fields.agentAccess = newValue }
    }

    /// So does letting a query cost more than before (BQ-3).
    var raisesLimit: Bool {
        guard kind == .bigquery else { return false }
        return fields.limit.maximumBytes > (original?.serviceKind == .bigquery ? original?.maximumBytesPerQuery : nil) ?? QueryLimits.defaultBytesPerQuery
    }
    /// And agents that stop using the login that limited them.
    var changesAgentLogin: Bool { original?.agentCredentials != nil && original?.agentCredentials != fields.agentCredentials }
    /// Who stops the changes of agents that can only read, if the last test could tell (D14).
    var guarantee: ReadOnlyGuarantee? {
        if case .succeeded(let report) = test, case .checked(let guarantee) = report.agents { guarantee } else { nil }
    }

    private var otherAliases: [String] { repository.all.filter { $0.id != connectionID }.map(\.alias) }

    // MARK: Choices

    func change(to kind: ServiceKind) {
        fields.server.change(to: kind)
        (missing, alternatives) = ([], [])
        // `http://127.0.0.1:8080` says nothing until the user says what it is.
        if case .failed = paste, (try? ConnectionStringParser.parse(pasteText, as: kind))?.config.serviceKind == kind { read(pasteText) }
    }

    func chooseMethod(_ method: LoginFields.Method, for owner: LoginOwner) {
        switch owner {
        case .user: fields.server.login.method = method
        case .agents: fields.agentLogin.method = method
        }
        if method == .awsIAM || method == .googleIAM { fields.server.requireVerifiedServer() }
    }

    /// Another database of the same file.
    func chooseAlternative(_ index: Int) {
        guard alternatives.indices.contains(index) else { return }
        alternative = index
        take(alternatives[index])
    }

    func copy(_ text: String) { clipboard.write(text, false) }

    // MARK: Connection strings

    /// Call it for every change of the field. Typing fills in the form live; pasted text is read and removed at once.
    func editPasteText(_ text: String) {
        let isPasted = isPaste(from: pasteText, to: text)
        pasteText = text
        guard !trimmed(text).isEmpty else {
            paste = .none
            isPasteTextVisible = true
            return
        }
        if isPasted { return read(text) }
        guard let parsed = try? ConnectionStringParser.parse(text, as: kind) else { return }
        if case .failed = paste { read(text) } else { apply(parsed) }
    }

    /// The user finished typing in the field: Return, or the focus went elsewhere.
    func finishPasteText() {
        if !trimmed(pasteText).isEmpty { fill(from: pasteText) }
    }

    /// Fills in the form from pasted or dropped text, or says why it cannot. The focus goes to what is still missing.
    func read(_ text: String) {
        focusRequest = fill(from: text) ? firstMissing ?? .name : .connectionString
    }

    private var firstMissing: FormField? { FormField.allCases.first(where: missingFields.contains) }

    @discardableResult
    private func fill(from text: String) -> Bool {
        pasteSource = "the connection string"
        do {
            try take(ConnectionStringParser.parse(text, as: kind), of: text)
            return true
        } catch {
            // Anything else may be a password or a private text that was in the clipboard by chance.
            let isAddress = text.contains("://") && text.utf8.count <= 4096 && !trimmed(text).contains(where: \.isNewline)
            pasteText = isAddress ? text : ""
            isPasteTextVisible = false
            paste = .failed(FailureText(error).message)
            return false
        }
    }

    /// - Parameter text: what was read.
    private func take(_ parsed: ParsedConnection, of text: String) {
        if kind == .bigquery, parsed.config.serviceKind == .bigquery, !trimmed(fields.server.bigQuery.project).isEmpty, trimmed(text).hasPrefix("{") {
            // A key says where its account is, and the user already said where the data is.
            takeGoogleLogin(of: parsed.config, for: .user)
            paste = .applied(notes: [])
        } else {
            apply(parsed)
            paste = .applied(notes: notes(of: parsed))
        }
        pasteText = ""
    }

    /// ⌘V anywhere in the form. False leaves the event to the focused text field.
    func handlePasteShortcut(in field: FormField?, isEditingText: Bool) -> Bool {
        let text = clipboard.read() ?? ""
        // No field takes an address or several lines, but one can take a name or a token.
        let isSuitable = !isEditingText || text.contains("://") || trimmed(text).contains(where: \.isNewline)
        guard field == .connectionString || (isSuitable && (try? ConnectionStringParser.parse(text, as: kind)) != nil) else { return false }
        read(text)
        return true
    }

    func pasteAnother() {
        paste = .none
        focusRequest = .connectionString
    }

    func editHost(_ text: String) {
        let isPasted = isPaste(from: fields.server.host, to: text)
        // A connection string pasted here would leave its password in sight.
        if isPasted, text.contains("://") { return read(text) }
        fields.server.host = text
        if isPasted { fields.server.separatePort() }
    }

    /// Typing adds one character at a time.
    private func isPaste(from old: String, to new: String) -> Bool {
        let start = new.commonPrefix(with: old).count
        let end = zip(new.dropFirst(start).reversed(), old.dropFirst(start).reversed()).prefix { $0 == $1 }.count
        return new.count - start - end > 1
    }

    private func apply(_ parsed: ParsedConnection) {
        take(parsed.config)
        missing = Set(parsed.missing.map { FormField($0, of: parsed.config.serviceKind) })
        (alternatives, alternative) = (parsed.alternatives.isEmpty ? [] : [parsed.config] + parsed.alternatives, 0)
    }

    private func take(_ config: ConnectionConfig) {
        var fields = fields
        hasLostAgentLogin = !fields.take(config)
        if trimmed(fields.name).isEmpty || fields.name == pastedName {
            fields.name = config.name
            pastedName = config.name
        }
        self.fields = fields
    }

    @ObservationIgnored private var hasLostAgentLogin = false

    /// The parser does not know what the user already chose.
    private func notes(of parsed: ParsedConnection) -> [String] {
        let isChosen = fields.environment != nil, parameters = parsed.config.parameterProblems.map(\.message)
        // What is wrong with a parameter is next to it, and goes away with it.
        let notes = parsed.notes.filter { note in
            !parameters.contains(note) && !(isChosen && note.contains("It is set to \(parsed.config.environment.displayName)"))
                && !(!parsed.alternatives.isEmpty && note.contains("The first one is used"))
        }
        return hasLostAgentLogin ? notes + ["The login of agents was for the other database, so it was removed."] : notes
    }

    // MARK: Files

    /// Something dropped on the form, or on the window of the connections.
    @discardableResult
    func take(_ item: DroppedItem) -> Task<Void, Never> {
        guard case .file(let url) = item else {
            if case .text(let text) = item { read(text) }
            return Task {}
        }
        pasteSource = "the file"
        return Task {
            do {
                switch try await FileContent.read(url) {
                case .database(let path): take(try ConnectionStringParser.parse(sqliteFile: path), of: "")
                case .text(let text): take(try ConnectionStringParser.parse(text, as: kind), of: text)
                case .certificate(let data): return try takeCertificate([data])
                }
                focusRequest = firstMissing ?? .name
            } catch {
                pasteText = ""
                paste = .failed(FailureText(error).message)
            }
        }
    }

    /// The database that the user chose for the connection. It is not opened.
    func takeDatabase(_ url: URL) {
        do {
            guard case .file(let file) = try ConnectionStringParser.parse(sqliteFile: url.path(percentEncoded: false)).config.service else { return }
            fields.server.file.path = file.path
        } catch {
            refusals[.file] = FailureText(error).message
        }
    }

    /// The JSON that Google gives for a service account.
    @discardableResult
    func takeKey(_ url: URL, for owner: LoginOwner) -> Task<Void, Never> {
        Task {
            do {
                guard case .text(let text) = try await FileContent.read(url), let config = try? ConnectionStringParser.parse(text).config,
                      case .google = config.authentication else { throw DBError.unsupported("This is not the JSON key of a service account of Google.") }
                takeGoogleLogin(of: config, for: owner)
            } catch {
                refusals[owner.field(.key)] = FailureText(error).message
            }
        }
    }

    private func takeGoogleLogin(of config: ConnectionConfig, for owner: LoginOwner) {
        let login = LoginFields(username: nil, password: nil, authentication: config.authentication, for: .bigquery)
        guard owner == .user else { return fields.agentLogin = login }
        fields.server.login = login
        if trimmed(fields.server.bigQuery.project).isEmpty { fields.server.bigQuery.project = ServerFields(config).bigQuery.project }
    }

    /// The certificate and its key, in one file or in two.
    @discardableResult
    func takeCertificate(_ urls: [URL]) -> Task<Void, Never> {
        Task {
            do {
                var files: [Data] = []
                for url in urls.prefix(4) { files.append(try await FileContent.data(of: url)) }
                try takeCertificate(files)
            } catch {
                refusals[.clientCertificate] = FailureText(error).message
            }
        }
    }

    private func takeCertificate(_ files: [Data]) throws(DBError) {
        guard fields.server.hasTransport else {
            throw .unsupported("It is a certificate, and \(kind.displayName) does not use one here. Choose a server first.")
        }
        var server = fields.server
        try server.addCertificate(files)
        // Without TLS nobody asks for it.
        if server.tlsMode == .disable { server.tlsMode = .verifyFull }
        fields.server = server
        focusRequest = .clientCertificate
    }

    // MARK: Test

    func runTest() {
        guard let config = validated() else { return }
        cancelTest()
        tested = fields.tested
        test = .running
        testTask = Task { [sessions] in
            let outcome: Test
            do { outcome = .succeeded(try await ConnectionTest.run(FileContent.withoutLinks(config), with: sessions)) } catch { outcome = .failed(FailureText(error)) }
            // Cancelled when the user stopped it or changed the server, maybe to start another one.
            if !Task.isCancelled { test = outcome }
        }
    }

    func cancelTest() {
        testTask?.cancel()
        testTask = nil
        tested = nil
        test = .idle
    }

    // MARK: End

    /// - Parameter opens: also opens the connection.
    @discardableResult
    func save(opens: Bool = false) -> Task<Void, Never> {
        guard !isSaving, let config = validated() else { return Task {} }
        isSaving = true
        return Task {
            defer { isSaving = false }
            let config = await FileContent.withoutLinks(config)
            do {
                let saved = isNew ? try await repository.add(config) : try await repository.update(config)
                cancelTest()
                onFinish(saved, opens)
            } catch {
                saveFailure = FailureText(error)
            }
        }
    }

    func cancel() {
        guard !isSaving else { return }
        cancelTest()
        onFinish(nil, false)
    }

    /// The connection, or `nil` after pointing at the first problem.
    private func validated() -> ConnectionConfig? {
        saveFailure = nil
        if paste == .none, !trimmed(pasteText).isEmpty {
            // Return in that field would otherwise use values that the user has not seen yet.
            read(pasteText)
            return nil
        }
        showsProblems = true
        fieldProblems = fields.problems(among: otherAliases)
        focusRequest = FormField.allCases.first { fieldProblems[$0] != nil }
        var config = fields.config(id: connectionID, among: otherAliases)
        config?.agentAccess = agentAccess
        // Nothing that the form does not show changes.
        if !hasDuration { config?.approvalDuration = original?.approvalDuration }
        return config
    }
}

extension FormField {
    /// Where the user fills in what a text left out.
    fileprivate init(_ missing: MissingField, of kind: ServiceKind) {
        self = switch missing {
        case .file: .file
        case .host: .host
        case .accountID: .accountID
        case .databaseID: .databaseID
        case .project: .project
        case .username: .username
        case .password: kind.usesToken ? .token : .password
        case .database: .database
        case .googleCredentials: .login(.key)
        case .caCertificate: .caCertificate
        case .clientCertificate: .clientCertificate
        }
    }
}

extension ServerFields {
    /// Whether a field that a text can leave out still has nothing that can be used.
    fileprivate func isEmpty(_ field: FormField) -> Bool {
        switch field {
        case .file: !Self.wholePath(file.path).hasPrefix("/")
        case .host: trimmed(host).isEmpty
        case .accountID: trimmed(d1.accountID).isEmpty
        case .databaseID: trimmed(d1.databaseID).isEmpty
        case .project: trimmed(bigQuery.project).isEmpty
        case .username: login.username.isEmpty
        case .password: login.password.isEmpty && !login.usesIAM(for: kind)
        case .token: trimmed(login[tokenOf: kind]).isEmpty
        case .database: database.isEmpty
        case .login(.key): login.method(for: kind) == .serviceAccountKey && login.key == nil
        case .caCertificate: hasCACertificate && !Self.wholePath(caCertificatePath).hasPrefix("/")
        case .clientCertificate: namedCertificate != nil
        default: false
        }
    }
}
