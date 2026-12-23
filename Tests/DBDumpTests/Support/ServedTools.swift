import DBCore
import Darwin
import Foundation
import Testing
@testable import DBPostgres

/// What a program needs to be served like `pg_dump` and `pg_restore`: it connects by itself, and speaks a bit of
/// https://www.postgresql.org/docs/current/protocol-flow.html
enum ToolScript {
    /// Connects and logs in. After it there are these functions:
    /// - `ask`: sends a statement and waits for the end of its answer, or for the message with the number of the second argument.
    ///   The rows of a COPY go to the standard output.
    /// - `rows`: sends the rows of a COPY and ends it.
    /// - `leave`: says goodbye.
    static let client = #"""
        for option in "$@"; do
          case "$option" in --host=*) host="${option#*=}";; --port=*) port="${option#*=}";; esac
        done
        size() { printf '\\%03o\\%03o\\%03o\\%03o' $(($1 >> 24 & 255)) $(($1 >> 16 & 255)) $(($1 >> 8 & 255)) $(($1 & 255)); }
        answer() {
          type=
          while [ "$type" != "$1" ]; do
            head=($(dd bs=1 count=5 <&3 2>/dev/null | od -An -tu1))
            [ ${#head[@]} = 5 ] || exit 3
            type=${head[0]} length=$(((head[1] << 24) + (head[2] << 16) + (head[3] << 8) + head[4] - 4))
            [ $length -gt 0 ] || continue
            # A row is a “d”.
            if [ $type = 100 ]; then dd bs=1 count=$length <&3 2>/dev/null; else dd bs=1 count=$length <&3 >/dev/null 2>&1; fi
          done
        }
        ask() { printf "Q$(size $((${#1} + 5)))%s\\0" "$1" >&3; answer "${2:-90}"; }
        rows() { printf "d$(size $((${#1} + 4)))%sc$(size 4)" "$1" >&3; answer 90; }
        leave() { printf "X$(size 4)" >&3; }
        exec 3<>"/dev/tcp/$host/$port" || exit 2
        printf '\0\0\0\027\0\003\0\0user\0database\0\0' >&3
        answer 90

        """#

    /// A `pg_dump` that writes how it was called and the rows of a table, which come from the server.
    static let dump = client + #"""
        echo "$1"
        echo 'pg_dump: dumping contents of table "public.users"' >&2
        ask 'COPY public.users (id, name) TO stdout;'
        leave
        """#

    /// A `pg_restore` for an archive with one table and its rows.
    static let restore = #"""
        table='CREATE TABLE public.users (id integer);'
        case "$*" in
        *--list*) printf ';     dbname: shop\n;     Dumped from database version: 17.2\n4; 1259 5 TABLE public users ana\n5; 0 5 TABLE DATA public users ana\n'; exit;;
        *--schema-only*) exit;;
        *--host=*) ;;
        *) echo "$table"; exit;;
        esac

        """# + client + #"""
        ask BEGIN
        echo 'pg_restore: creating TABLE "public.users"' >&2
        ask "$table"
        echo 'pg_restore: processing data for table "public.users"' >&2
        ask 'COPY public.users (id) FROM stdin;' 71
        rows $'1\n2\n'
        ask COMMIT
        leave
        """#
}

/// Where the programs of the tests connect. In a sandbox no Unix socket can listen, so they come through TCP, and the kernel says whose each
/// connection is here too.
final class LoopbackListener: ToolListener {
    let host = "127.0.0.1"
    let port: Int
    private let descriptor: Int32

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        self.descriptor = descriptor
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(length)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr(host)
        let isListening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                Darwin.bind(descriptor, pointer, length) == 0 && listen(descriptor, 8) == 0 && getsockname(descriptor, pointer, &length) == 0
            }
        }
        port = Int(UInt16(bigEndian: address.sin_port))
        try #require(isListening)
        LocalSocket.configure(descriptor)
    }

    deinit { Darwin.close(descriptor) }

    func accept() async throws -> (socket: LocalSocket, process: pid_t?) {
        while true {
            var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(descriptor, $0, &length) }
            }
            if client >= 0 { return (LocalSocket(client), Self.owner(ofPort: address.sin_port)) }
            try await LocalSocket.wait(for: .read, on: descriptor)
        }
    }

    func close() {}

    /// The child of this process that has the port, in network order.
    private static func owner(ofPort port: in_port_t) -> pid_t? {
        var children = [pid_t](repeating: 0, count: 1024)
        let count = proc_listchildpids(getpid(), &children, Int32(children.count * MemoryLayout<pid_t>.stride))
        return children.prefix(max(0, Int(count))).first { process in
            var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: 256)
            let stride = MemoryLayout<proc_fdinfo>.stride
            let size = proc_pidinfo(process, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
            return descriptors.prefix(max(0, Int(size)) / stride).contains { descriptor in
                var info = socket_fdinfo()
                let expected = Int32(MemoryLayout<socket_fdinfo>.size)
                guard descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET),
                      proc_pidfdinfo(process, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, expected) == expected, info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return false }
                return in_port_t(truncatingIfNeeded: info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport) == port
            }
        }
    }
}
