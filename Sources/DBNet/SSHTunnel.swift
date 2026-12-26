import DBCore
import Foundation
import Synchronization

/// A local port forwarded through the system `ssh`, which brings `~/.ssh/config`, the agent and the user's keys (ENG-2).
///
/// Connect to `localEndpoint` and pass the original host as `tlsServerName`. Closing or releasing the tunnel stops `ssh`.
public final class SSHTunnel: Sendable {
    public static let systemExecutable = URL(filePath: "/usr/bin/ssh")

    /// Another process can take the local port before `ssh` does. It is so unlikely that more than a few times means another problem.
    private static let maximumAttempts = 3

    public let localEndpoint: HostPort
    private let process: ChildProcess

    /// Starts `ssh` and returns once it listens on `localEndpoint`, which happens after it authenticated.
    /// `executable` is only replaced by tests; it must listen itself, not through a child process.
    public static func open(_ config: SSHConfig, to target: HostPort, timeout: Duration = .seconds(30),
                            executable: URL = systemExecutable) async throws -> SSHTunnel {
        let deadline = ContinuousClock.now + timeout
        var attempt = 1
        while true {
            let tunnel = try start(config, to: target, timeout: timeout, executable: executable)
            let process = tunnel.process
            do {
                let remaining = ContinuousClock.now.duration(to: deadline)
                let isListening = try await withTimeout(remaining, process.failureMessage(config.host, "It did not connect in time.")) {
                    try await tunnel.waitUntilListening(config.host)
                }
                if isListening { return tunnel }
                guard attempt < maximumAttempts else { throw DBError.tunnel(process.failureMessage(config.host, "No local port is available.")) }
            } catch {
                tunnel.close()
                throw (error as? DBError).map { if case .timeout(let message) = $0 { .tunnel(message) } else { $0 } } ?? DBError.cancelled
            }
            tunnel.close()
            attempt += 1
        }
    }

    private static func start(_ config: SSHConfig, to target: HostPort, timeout: Duration, executable: URL) throws(DBError) -> SSHTunnel {
        let port = try LocalPort.pickFree()
        let arguments = try arguments(config, to: target, localPort: port, timeout: timeout)
        return SSHTunnel(localEndpoint: HostPort(host: "127.0.0.1", port: port),
                         process: try ChildProcess(executable: executable, arguments: arguments))
    }

    private init(localEndpoint: HostPort, process: ChildProcess) {
        self.localEndpoint = localEndpoint
        self.process = process
    }

    deinit { process.terminate() }

    /// False once `ssh` exited, for example because the network dropped.
    public var isOpen: Bool { process.isRunning }

    public func close() { process.terminate() }

    /// False if another process took the port before `ssh` did. In that case `ssh` stays connected, but it is of no use.
    private func waitUntilListening(_ host: String) async throws -> Bool {
        let port = localEndpoint.port
        while true {
            // Read before asking the kernel: if a forward of the user's configuration has the same port as ours, `ssh` reports
            // that one after it listens on ours.
            let wasRefused = process.hasReported("cannot listen to port: \(port)")
            // Asking the kernel instead of connecting has two advantages: the database server does not see a stray connection
            // (MySQL blocks hosts that make too many), and another process that took the port first is not mistaken for ssh.
            if process.isListening(on: port) { return true }
            if wasRefused { return false }
            guard process.isRunning else {
                await process.waitForOutput()
                throw DBError.tunnel(process.failureMessage(host, "ssh ended without an explanation."))
            }
            do { try await Task.sleep(for: .milliseconds(30)) } catch { throw DBError.cancelled }
        }
    }

    // MARK: Arguments

    static func arguments(_ config: SSHConfig, to target: HostPort, localPort: Int, timeout: Duration) throws(DBError) -> [String] {
        let host = try validated(config.host, "SSH host")
        var targetHost = try validated(target.host, "database host")
        // A slash would turn the destination into the path of a Unix socket.
        guard !targetHost.contains("/") else { throw .tunnel("The database host has characters that are not valid.") }
        if targetHost.contains(":"), !targetHost.hasPrefix("[") { targetHost = "[\(targetHost)]" }
        guard (1...65535).contains(target.port) else { throw .tunnel("\(target.port) is not a valid database port.") }

        var arguments = ["-N", "-T"]
        for option in [
            "BatchMode=yes", "ServerAliveInterval=15", "ServerAliveCountMax=3",
            "ConnectTimeout=\(max(1, min(timeout.components.seconds, 600)))",
            // The user's configuration can have forwards of its own, and one of them may be in use by another `ssh` (often ours, to
            // another server). That must not end this one. `waitUntilListening` looks after our forward, and needs the errors.
            "ExitOnForwardFailure=no", "LogLevel=INFO",
            // With a shared master connection the forward would belong to another process and outlive this one.
            "ControlMaster=no", "ControlPath=none",
            "ForwardAgent=no", "PermitLocalCommand=no",
        ] { arguments += ["-o", option] }
        if let port = config.port {
            guard (1...65535).contains(port) else { throw .tunnel("\(port) is not a valid SSH port.") }
            arguments += ["-p", String(port)]
        }
        if let username = config.username, !username.isEmpty { arguments += ["-l", try validated(username, "SSH user")] }
        if let file = config.identityFile, !file.isEmpty {
            guard !file.hasPrefix("-"), !file.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
            else { throw .tunnel("The SSH key path is not valid.") }
            // Otherwise the agent offers all its other keys first, and servers hang up after a few (six by default).
            arguments += ["-i", file, "-o", "IdentitiesOnly=yes"]
        }
        return arguments + ["-L", "127.0.0.1:\(localPort):\(targetHost):\(target.port)", "--", host]
    }

    /// Values from a pasted connection string must not become options, nor reach a shell through a `ProxyCommand`.
    private static func validated(_ value: String, _ label: String) throws(DBError) -> String {
        guard !value.isEmpty else { throw .tunnel("The \(label) is empty.") }
        guard !value.hasPrefix("-") else { throw .tunnel("The \(label) cannot start with “-”.") }
        let forbidden = Set(" \"'`$\\;&<>|(){}*?!#^~".unicodeScalars)
        guard !value.unicodeScalars.contains(where: { forbidden.contains($0) || $0.value < 0x20 || $0.value == 0x7F || $0.properties.isWhitespace })
        else { throw .tunnel("The \(label) has characters that are not valid.") }
        return value
    }
}

private enum LocalPort {
    /// A loopback port that was free a moment ago. If another process takes it first, `SSHTunnel.open` tries another one.
    ///
    /// At random, and not the one that macOS would give. It gives them in order, with one count for sockets and another one for Network.framework. When one
    /// of them is right behind the other, the port that a socket just left is the next one of somebody else, and so are the ones of the next attempts.
    static func pickFree() throws(DBError) -> Int {
        for _ in 0..<100 {
            let port = Int.random(in: 49152...65535)
            if isFree(port) { return port }
        }
        throw .tunnel("No local port is available.")
    }

    private static func isFree(_ port: Int) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }
}
