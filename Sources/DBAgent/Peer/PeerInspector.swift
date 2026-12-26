import Darwin
import Foundation

public protocol PeerInspecting: Sendable {
    /// Who is at the other end of a connected Unix socket, or `nil` when it must not be attended: another user, or nobody (SEC-1).
    func identify(_ descriptor: Int32) -> PeerIdentity?
    /// Only the number of that process, which is cheap to know. `nil` if it already left.
    func process(of descriptor: Int32) -> Int32?
}

extension PeerInspecting {
    public func process(of descriptor: Int32) -> Int32? {
        var pid = pid_t(0), size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        return pid
    }
}

/// Asks the kernel (APR-2). Names are for the user to recognise the requester; they prove nothing, because a process of the
/// same user can call itself anything.
public struct PeerInspector: PeerInspecting {
    private static let maximumDepth = 32
    private static let maximumName = 100
    private static let shells: Set = ["sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh"]
    private static let runtimes: Set = ["node", "bun", "deno", "ruby", "perl", "php", "python"]
    /// They run another command and end with it, so they are not who asks.
    private static let wrappers: Set = ["env", "timeout", "gtimeout", "nice", "nohup", "time", "xargs"]
    private static let login = "/usr/bin/login"
    /// Options without a value. After any other one it is not clear which argument is the script, and it could be a secret.
    private static let plainOptions: Set = ["-u", "-B", "-I", "-E", "-s", "-S", "-O", "--no-warnings", "--enable-source-maps", "--expose-gc"]

    private let processes: any ProcessTable
    private let user: uid_t

    public init() { self.init(processes: KernelProcessTable()) }

    /// - Parameter user: The only one whose processes are attended.
    init(processes: any ProcessTable, user: uid_t = geteuid()) {
        self.processes = processes
        self.user = user
    }

    public func identify(_ descriptor: Int32) -> PeerIdentity? {
        var peer = uid_t.max, group = gid_t.max
        guard getpeereid(descriptor, &peer, &group) == 0, peer == user else { return nil }
        return process(of: descriptor).map(identity)
    }

    func identity(of peer: Int32) -> PeerIdentity {
        var chain: [PeerProcess] = []
        var apps: [String?] = []
        var seen: Set<Int32> = []
        var next = peer
        // Process 1 starts everything and says nothing.
        while next > 1, seen.count < Self.maximumDepth, seen.insert(next).inserted {
            let pid = next
            let path = processes.executablePath(of: pid)
            let summary = processes.summary(of: pid)
            guard path != nil || summary != nil else { break }
            next = summary?.parent ?? 0
            // Terminal starts each shell through it.
            if path == Self.login { continue }
            let app = path.flatMap(Self.appBundle)
            // The helpers of an app and its main process are one thing for the user.
            if let app, apps.last == app {
                chain.removeLast()
                apps.removeLast()
            }
            chain.append(PeerProcess(pid: pid, name: name(of: pid, path: path, command: summary?.command, app: app), path: path))
            apps.append(app)
        }
        if chain.isEmpty { chain = [PeerProcess(pid: peer, name: "Unknown process")] }
        return PeerIdentity(chain: chain, workingDirectory: processes.workingDirectory(of: peer).map { UntrustedText.singleLine($0, limit: 1_024) }, anchor: anchor(of: peer))
    }

    // MARK: Who lasts

    /// Agents start a shell, often with a session of its own, for each command, so neither says that two commands come from the same place. This is the
    /// closest process over them that is not a shell. When the user types the command there is none before the app of the terminal, which has other tabs,
    /// so it stops at the shell of the tab.
    ///
    /// A doubt gives a process that ends sooner, and then the user is asked again.
    private func anchor(of peer: Int32) -> PeerAnchor? {
        var next = processes.summary(of: peer)?.parent ?? 0
        var seen: Set = [peer]
        while next > 1, seen.count < Self.maximumDepth, seen.insert(next).inserted {
            let pid = next, path = processes.executablePath(of: pid)
            // Of another user, such as the `sudo` that ran it, or it just ended.
            guard let origin = processes.origin(of: pid), let summary = processes.summary(of: pid) else { return nil }
            next = summary.parent
            let program = Self.lastComponent(path ?? summary.command), isTerminal = Self.shells.contains(Self.family(of: program))
            if isTerminal {
                let isFirst = origin.leadsSession || processes.executablePath(of: summary.parent) == Self.login
                guard origin.hasTerminal, isFirst, !Self.runsCommand(processes.arguments(of: pid)) else { continue }
            } else if Self.wrappers.contains(program) { continue }
            return PeerAnchor(process: .init(pid: pid, startedAt: origin.startedAt, path: path),
                              name: name(of: pid, path: path, command: summary.command, app: path.flatMap(Self.appBundle)), isTerminal: isTerminal)
        }
        return nil
    }

    /// `zsh -lc '…'`. Some agents give each command a terminal too.
    private static func runsCommand(_ arguments: [String]) -> Bool {
        arguments.dropFirst().prefix { $0.hasPrefix("-") }.contains { !$0.hasPrefix("--") && $0.contains("c") }
    }

    /// `python3.12` is `python`.
    private static func family(of program: String) -> String { String(program.lowercased().prefix { !$0.isNumber && $0 != "." }) }

    // MARK: Names

    private func name(of pid: Int32, path: String?, command: String?, app: String?) -> String {
        let program = Self.lastComponent(path ?? command ?? "")
        let name = UntrustedText.singleLine(fullName(of: program, pid: pid, app: app), limit: Self.maximumName)
        return name.isEmpty ? "Unknown process" : name
    }

    private func fullName(of program: String, pid: Int32, app: String?) -> String {
        let family = Self.family(of: program)
        let isShell = Self.shells.contains(family)
        if isShell || Self.runtimes.contains(family) {
            let arguments = processes.arguments(of: pid)
            if let script = Self.script(in: arguments, isPython: family == "python") { return "\(program) \(script)" }
            return isShell ? program : Self.titled(program, arguments)
        }
        if let app { return String(Self.lastComponent(app).dropLast(".app".count)) }
        // Some tools name the executable after its version, for example `claude/versions/2.1.0`.
        return program.first?.isLetter == true ? program : Self.titled(program, processes.arguments(of: pid))
    }

    /// Adds the name that the process gave itself, if it is another one.
    private static func titled(_ program: String, _ arguments: [String]) -> String {
        guard let title = arguments.first?.split(whereSeparator: \.isWhitespace).first.map({ lastComponent(String($0)) }),
              !title.isEmpty, title != program else { return program }
        return "\(title) (\(program))"
    }

    private static func script(in arguments: [String], isPython: Bool) -> String? {
        var rest = arguments.dropFirst()
        while let argument = rest.popFirst() {
            if isPython, argument == "-m" { return rest.first.map { "-m \($0)" } }
            guard argument.hasPrefix("-") else { return argument.isEmpty ? nil : lastComponent(argument) }
            guard argument.hasPrefix("--") && argument.contains("=") || plainOptions.contains(argument) else { return nil }
        }
        return nil
    }

    /// Path of the outermost bundle when the executable is the main program of an app. Command line tools that come inside an app,
    /// as this one's, are in other folders.
    private static func appBundle(of path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 3, parts.suffix(3).prefix(2) == ["Contents", "MacOS"],
              let first = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return parts[...first].joined(separator: "/")
    }

    private static func lastComponent(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? "" }
}
