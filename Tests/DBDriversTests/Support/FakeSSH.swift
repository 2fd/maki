import DBCore
import Darwin
import Foundation
import Synchronization
import Testing

/// For the files of the tests. `temporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
let temporaryFolder = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(filePath: $0, directoryHint: .isDirectory) }
    ?? FileManager.default.temporaryDirectory

/// A stand-in for `ssh -L`: it listens on the forwarded port and copies bytes to the fake server that `routes` names. Like the
/// real one, it accepts first and hangs up when it cannot reach the server.
final class FakeSSH: Sendable {
    struct Launch: Sendable, Hashable {
        let pid: pid_t
        /// `host:port` as asked for in `-L`.
        let server: String
        let sshHost: String
    }

    let executable: URL
    private let folder: URL

    /// - Parameter routes: Names that exist only behind the SSH host, with the port of a fake server on this Mac.
    init(routes: [String: Int]) throws {
        folder = temporaryFolder.appending(path: "fake-ssh-\(UUID().uuidString)")
        executable = folder.appending(path: "ssh")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(routes.map { "\($0.key) \($0.value)\n" }.joined().utf8).write(to: folder.appending(path: "routes"))
        try Data(Self.script.replacing("FOLDER", with: folder.path).utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    deinit {
        for launch in (try? launches) ?? [] { kill(launch.pid, SIGKILL) }
        try? FileManager.default.removeItem(at: folder)
    }

    /// From now on it ends with this message instead of listening.
    func fail(with message: String) throws { try Data(message.utf8).write(to: folder.appending(path: "failure")) }
    /// From now on it waits before listening.
    func delay(seconds: Double) throws { try Data("\(seconds)".utf8).write(to: folder.appending(path: "delay")) }

    /// Every process started so far.
    var launches: [Launch] {
        get throws {
            guard let text = try? String(contentsOf: folder.appending(path: "launches"), encoding: .utf8) else { return [] }
            return try text.split(separator: "\n").map { line in
                let fields = line.split(separator: " ").map(String.init)
                try #require(fields.count == 3)
                return Launch(pid: try #require(pid_t(fields[0])), server: fields[1], sshHost: fields[2])
            }
            // Another program of this Mac took their port, and the app started another one instead.
            .filter { !FileManager.default.fileExists(atPath: folder.appending(path: "taken-\($0.pid)").path) }
        }
    }

    var running: [Launch] { get throws { try launches.filter { kill($0.pid, 0) == 0 } } }

    /// As when the network drops for long enough. Returns once the processes ended.
    func drop() async throws {
        for launch in try running { kill(launch.pid, SIGKILL) }
        try await waitUntil { try running.isEmpty }
    }

    /// The session knows it too. Until then, what is sent goes to a connection that ends without an answer, and nobody can say if it ran.
    func drop(under session: any DatabaseSession) async throws {
        try await drop()
        try await waitUntil {
            do { try await session.ping() } catch { return error as? DBError == .connection("The SSH tunnel dropped.") }
            return false
        }
    }

    /// The processes stay, but nothing moves.
    func freeze() throws { for launch in try running { kill(launch.pid, SIGSTOP) } }

    private static let script = #"""
    #!/usr/bin/perl
    use strict; use warnings;
    use IO::Socket::INET; use IO::Select;
    $SIG{PIPE} = 'IGNORE';

    sub content { open(my $file, '<', "FOLDER/$_[0]") or return ''; local $/; return <$file> // ''; }

    my ($forward) = map { $ARGV[$_] eq '-L' ? $ARGV[$_ + 1] : () } 0 .. $#ARGV;
    my ($port, $server) = $forward =~ /^127\.0\.0\.1:(\d+):(.+)$/ or die;
    open(my $log, '>>', "FOLDER/launches") or die;
    syswrite($log, "$$ $server $ARGV[-1]\n");
    if (my $failure = content('failure')) { print STDERR $failure; exit 255; }
    if (my $delay = content('delay')) { select(undef, undef, undef, $delay); }

    my %routes = map { split ' ' } split /\n/, content('routes');
    my $listener = IO::Socket::INET->new(Listen => 20, LocalAddr => '127.0.0.1', LocalPort => $port);
    if (!$listener) {
        my $reason = $!;
        open(my $mark, '>', "FOLDER/taken-$$") or die;
        close $mark;
        # As the real one, which stays connected.
        print STDERR "bind [127.0.0.1]:$port: $reason\nchannel_setup_fwd_listener_tcpip: cannot listen to port: $port\n";
        sleep 60; exit 255;
    }
    my $sockets = IO::Select->new($listener);
    my %other;
    while (my @ready = $sockets->can_read) {
        for my $socket (@ready) {
            if ($socket == $listener) {
                my $client = $listener->accept or next;
                my $target = $routes{$server} && IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $routes{$server});
                if (!$target) { close $client; next; }
                ($other{$client}, $other{$target}) = ($target, $client);
                $sockets->add($client, $target);
                next;
            }
            my $peer = $other{$socket} or next;
            my $count = sysread($socket, my $data, 65536);
            if ($count) {
                my $sent = 0;
                while ($sent < $count) { my $n = syswrite($peer, $data, $count - $sent, $sent) or last; $sent += $n; }
            } else {
                $sockets->remove($socket, $peer);
                delete @other{$socket, $peer};
                close $socket; close $peer;
            }
        }
    }
    """#
}

/// Polls for something that another process or task does.
func waitUntil(_ limit: Duration = .seconds(10), _ condition: () async throws -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("nothing happened in \(limit)", sourceLocation: sourceLocation)
}
