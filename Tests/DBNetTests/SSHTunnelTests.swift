import DBCore
import Darwin
import Foundation
import Testing
@testable import DBNet

let temporaryFolder = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(filePath: $0, directoryHint: .isDirectory) }
    ?? FileManager.default.temporaryDirectory

/// Waits for a process that somebody else stops.
func hasExited(_ pid: pid_t) async throws -> Bool {
    for _ in 0..<300 {
        if kill(pid, 0) != 0, errno == ESRCH { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return false
}

/// A stand-in for `ssh`: records its arguments, process number and port, then runs `body` with `$port` set to the forwarded port.
private final class FakeSSH: Sendable {
    let executable: URL

    init(_ body: String) throws {
        executable = temporaryFolder.appending(path: "fake-ssh-\(UUID().uuidString)")
        let script = """
        #!/bin/bash
        printf '%s\\n' "$@" > "$0.arguments"
        while [[ $# -gt 0 ]]; do [[ $1 == -L ]] && forward="$2"; shift; done
        IFS=: read -r _ port _ <<< "$forward"
        echo "$$ $port" >> "$0.launches"
        \(body)
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    deinit {
        for file in [executable] + ["arguments", "launches"].map(executable.appendingPathExtension) { try? FileManager.default.removeItem(at: file) }
    }

    static let listening = "exec /usr/bin/nc -k -l 127.0.0.1 $port"

    private func read(_ suffix: String) throws -> String { try String(contentsOf: executable.appendingPathExtension(suffix), encoding: .utf8) }
    var arguments: [String] { get throws { try read("arguments").split(separator: "\n").map(String.init) } }
    /// Every process started so far.
    var launches: [(pid: pid_t, port: Int)] {
        get throws {
            try read("launches").split(separator: "\n").map { line in
                let numbers = line.split(separator: " ").compactMap { Int($0) }
                try #require(numbers.count == 2)
                return (pid_t(numbers[0]), numbers[1])
            }
        }
    }

    /// Whether there are no processes left.
    func hasExited() async throws -> Bool {
        let all = try launches
        for launch in all where try await !DBNetTests.hasExited(launch.pid) { return false }
        return !all.isEmpty
    }
}

@Suite(.timeLimit(.minutes(1))) struct SSHTunnelTests {
    private let target = HostPort(host: "db.internal", port: 5432)

    @Test func opensOnceTheForwardListens() async throws {
        let ssh = try FakeSSH("sleep 0.3; " + FakeSSH.listening)
        let tunnel = try await SSHTunnel.open(SSHConfig(host: "bastion"), to: target, timeout: .seconds(20), executable: ssh.executable)
        #expect(tunnel.isOpen)
        #expect(tunnel.localEndpoint.host == "127.0.0.1")
        let stream = try await ByteStream.connect(to: tunnel.localEndpoint, tls: TLSConfig(mode: .disable), tlsServerName: "db.internal")
        #expect(stream.isOpen)

        let arguments = try ssh.arguments
        #expect(arguments.suffix(4) == ["-L", "127.0.0.1:\(tunnel.localEndpoint.port):db.internal:5432", "--", "bastion"])
        #expect(arguments.contains("-N"))
        for option in ["BatchMode=yes", "ExitOnForwardFailure=no", "ServerAliveInterval=15"] {
            let index = try #require(arguments.firstIndex(of: option))
            #expect(arguments[index - 1] == "-o")
        }

        tunnel.close()
        #expect(try await ssh.hasExited())
        #expect(!tunnel.isOpen)
    }

    @Test func releasingTheTunnelStopsSSH() async throws {
        let ssh = try FakeSSH(FakeSSH.listening)
        var tunnel: SSHTunnel? = try await SSHTunnel.open(SSHConfig(host: "bastion"), to: target, timeout: .seconds(20), executable: ssh.executable)
        #expect(tunnel?.isOpen == true)
        tunnel = nil
        #expect(try await ssh.hasExited())
    }

    @Test func reportsWhatSSHSaid() async throws {
        let ssh = try FakeSSH("printf 'Warning: \\033[31mred\\n\\nme@bastion: Permission denied (publickey).\\r\\n' >&2; exit 255")
        await #expect(throws: DBError.tunnel("The SSH tunnel through “bastion” failed: Warning: [31mred me@bastion: Permission denied (publickey).")) {
            try await SSHTunnel.open(SSHConfig(host: "bastion"), to: target, timeout: .seconds(20), executable: ssh.executable)
        }
    }

    @Test func survivesAFloodOfErrors() async throws {
        let ssh = try FakeSSH("yes 'some noise' | head -c 3000000 >&2; echo 'the end' >&2; exit 1")
        let error = await #expect(throws: DBError.self) {
            try await SSHTunnel.open(SSHConfig(host: "bastion"), to: target, timeout: .seconds(20), executable: ssh.executable)
        }
        guard case .tunnel(let message) = error else { return #expect(Bool(false)) }
        #expect(message.hasSuffix("the end"))
        #expect(message.count < 1500)
    }

    /// `ssh` stays connected without our forward. The first one here never listens.
    @Test func triesAnotherPortWhenTheFirstIsTaken() async throws {
        let ssh = try FakeSSH("""
        if [[ $(wc -l < "$0.launches") -eq 1 ]]; then
            printf 'bind [127.0.0.1]:%s: Address already in use\\r\\nchannel_setup_fwd_listener_tcpip: cannot listen to port: %s\\r\\n' $port $port >&2
            exec sleep 60
        fi
        """ + "\n" + FakeSSH.listening)
        let started = ContinuousClock.now
        let tunnel = try await SSHTunnel.open(SSHConfig(host: "bastion"), to: target, timeout: .seconds(20), executable: ssh.executable)
        #expect(started.duration(to: .now) < .seconds(10))
        #expect(tunnel.isOpen)
        let launches = try ssh.launches
        #expect(launches.count == 2 && launches[0].port != launches[1].port)
        #expect(tunnel.localEndpoint.port == launches.last?.port)
        #expect(try await hasExited(launches[0].pid))
    }

    @Test func givesUpWhenNoPortCanBeUsed() async throws {
        let ssh = try FakeSSH("echo \"cannot listen to port: $port\" >&2; exec sleep 60")
        let error = await #expect(throws: DBError.self) {
            try await SSHTunnel.open(SSHConfig(host: "bastion"), to: target, timeout: .seconds(20), executable: ssh.executable)
        }
        guard case .tunnel(let message) = error else { return #expect(Bool(false)) }
        #expect(message.hasPrefix("The SSH tunnel through “bastion” failed: cannot listen to port: "))
        #expect(try ssh.launches.count == 3)
        #expect(try await ssh.hasExited())
    }

    /// The user's own forwards may fail, for example because a terminal has them open.
    @Test func ignoresAnotherForwardThatFails() async throws {
        let ssh = try FakeSSH("echo \"cannot listen to port: ${port}0\" >&2; echo 'cannot listen to port: 5432' >&2; sleep 0.3; " + FakeSSH.listening)
        let tunnel = try await SSHTunnel.open(SSHConfig(host: "bastion"), to: target, timeout: .seconds(20), executable: ssh.executable)
        #expect(tunnel.isOpen)
        #expect(try ssh.launches.count == 1)
    }

    @Test func timesOutAndStopsSSH() async throws {
        let ssh = try FakeSSH("exec sleep 60")
        await #expect(throws: DBError.tunnel("The SSH tunnel through “bastion” failed: It did not connect in time.")) {
            try await SSHTunnel.open(SSHConfig(host: "bastion"), to: target, timeout: .milliseconds(1500), executable: ssh.executable)
        }
        #expect(try await ssh.hasExited())
    }

    @Test func cancellingStopsSSH() async throws {
        let ssh = try FakeSSH("exec sleep 60")
        let opening = Task { [target] in
            try await SSHTunnel.open(SSHConfig(host: "bastion"), to: target, timeout: .seconds(30), executable: ssh.executable)
        }
        while (try? ssh.launches.isEmpty) != false { try await Task.sleep(for: .milliseconds(10)) }
        opening.cancel()
        await #expect(throws: DBError.cancelled) { try await opening.value }
        #expect(try await ssh.hasExited())
    }

    @Test func reportsAMissingExecutable() async {
        await #expect(throws: DBError.tunnel("nothing could not be started.")) {
            try await SSHTunnel.open(SSHConfig(host: "bastion"), to: target, executable: URL(filePath: "/nonexistent/nothing"))
        }
    }

    /// A process that takes the port before ssh does must not receive the database password.
    @Test func doesNotTrustAPortOfAnotherProcess() async throws {
        let server = try await TestServer { _, _ in }
        let child = try ChildProcess(executable: URL(filePath: "/bin/sleep"), arguments: ["30"])
        defer { child.terminate() }
        #expect(!child.isListening(on: server.port))
    }

    // MARK: Arguments

    private func arguments(_ config: SSHConfig, to target: HostPort? = nil) throws -> [String] {
        try SSHTunnel.arguments(config, to: target ?? self.target, localPort: 6000, timeout: .seconds(10))
    }

    @Test func passesTheConfigurationAsSeparateArguments() throws {
        let config = SSHConfig(host: "bastion.example.com", port: 2222, username: "deploy", identityFile: "~/.ssh/my key")
        #expect(try arguments(config).suffix(12)
            == ["-p", "2222", "-l", "deploy", "-i", "~/.ssh/my key", "-o", "IdentitiesOnly=yes", "-L", "127.0.0.1:6000:db.internal:5432", "--", "bastion.example.com"])
        #expect(try arguments(config, to: HostPort(host: "::1", port: 1)).contains("127.0.0.1:6000:[::1]:1"))
        // Without a chosen key, the agent and the user's configuration decide.
        #expect(try !arguments(SSHConfig(host: "bastion")).contains("IdentitiesOnly=yes"))
    }

    /// Asks the real `ssh` what it understood, with a configuration that wants the opposite.
    @Test func winsOverTheUserConfiguration() throws {
        let file = temporaryFolder.appending(path: "ssh-config-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("Host bastion\n LocalForward 15432 db1:5432\n ExitOnForwardFailure yes\n LogLevel QUIET\n IdentitiesOnly no\n ControlMaster auto\n".utf8)
            .write(to: file)
        let ssh = Process(), output = Pipe()
        ssh.executableURL = SSHTunnel.systemExecutable
        // Any file will do as the key: a missing one is ignored.
        ssh.arguments = try ["-F", file.path, "-G"] + arguments(SSHConfig(host: "bastion", identityFile: file.path))
        ssh.standardOutput = output
        try ssh.run()
        let answer = try output.fileHandleForReading.readToEnd()
        let lines = String(decoding: try #require(answer), as: UTF8.self).split(separator: "\n")
        for line in ["exitonforwardfailure no", "loglevel INFO", "identitiesonly yes", "identityfile \(file.path)", "controlmaster false",
                     "localforward [127.0.0.1]:6000 [db.internal]:5432"] {
            #expect(lines.contains(Substring(line)), "\(line)")
        }
    }

    @Test(arguments: [
        SSHConfig(host: "-oProxyCommand=touch /tmp/x"), SSHConfig(host: ""), SSHConfig(host: "a b"), SSHConfig(host: "a\nb"), SSHConfig(host: "a`id`"),
        SSHConfig(host: "a;id"), SSHConfig(host: "$(id)"), SSHConfig(host: "h", username: "-oProxyCommand=x"), SSHConfig(host: "h", username: "a|b"),
        SSHConfig(host: "h", identityFile: "-F/tmp/x"), SSHConfig(host: "h", identityFile: "a\u{0}b"), SSHConfig(host: "h", port: 0),
        SSHConfig(host: "h", port: 70000),
    ])
    func rejectsInjectedOptions(config: SSHConfig) {
        #expect(throws: DBError.self) { try arguments(config) }
    }

    @Test(arguments: [HostPort(host: "-x", port: 1), HostPort(host: "/var/run/db.sock", port: 1), HostPort(host: "", port: 1), HostPort(host: "h", port: 0)])
    func rejectsInvalidTargets(target: HostPort) {
        #expect(throws: DBError.self) { try arguments(SSHConfig(host: "bastion"), to: target) }
    }
}
