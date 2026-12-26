import Darwin

/// What the system knows about running processes. Each answer is `nil` or empty when the process ended or belongs to
/// someone who does not allow it.
protocol ProcessTable: Sendable {
    func summary(of pid: Int32) -> ProcessSummary?
    func executablePath(of pid: Int32) -> String?
    /// As given by whoever started the process, and it can rewrite them. They may have secrets: never show or keep them whole.
    func arguments(of pid: Int32) -> [String]
    func workingDirectory(of pid: Int32) -> String?
    func origin(of pid: Int32) -> ProcessOrigin?
}

struct ProcessSummary: Sendable {
    var parent: Int32
    /// At most 15 bytes of the name of the executable.
    var command: String
}

/// When a process started, and what it has to do with a terminal.
struct ProcessOrigin: Sendable {
    /// Microseconds since 1970. With the number of the process, it is never the one of another process.
    var startedAt: UInt64
    var leadsSession: Bool
    var hasTerminal: Bool
}

struct KernelProcessTable: ProcessTable {
    /// This flavor also answers about processes of other users, such as the `login` between Terminal and the shell.
    func summary(of pid: Int32) -> ProcessSummary? {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { return nil }
        return ProcessSummary(parent: Int32(truncatingIfNeeded: info.pbsi_ppid), command: withUnsafeBytes(of: info.pbsi_comm) { Self.text($0) })
    }

    /// Only of the processes of the same user.
    func origin(of pid: Int32) -> ProcessOrigin? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return ProcessOrigin(startedAt: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec, leadsSession: info.pbi_flags & UInt32(PROC_FLAG_SLEADER) != 0,
                             hasTerminal: info.pbi_flags & UInt32(PROC_FLAG_CONTROLT) != 0)
    }

    func executablePath(of pid: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return buffer.withUnsafeBytes { Self.text($0) }
    }

    func workingDirectory(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { Self.text($0) }
        return path.isEmpty ? nil : path
    }

    func arguments(of pid: Int32) -> [String] {
        // With a smaller buffer the kernel gives the end of the block instead of the start.
        var names = [CTL_KERN, KERN_ARGMAX], maximum = Int32(0), size = MemoryLayout<Int32>.size
        guard sysctl(&names, 2, &maximum, &size, nil, 0) == 0, (1...16 * 1024 * 1024).contains(maximum) else { return [] }
        var buffer = [UInt8](repeating: 0, count: Int(maximum))
        size = buffer.count
        names = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&names, 3, &buffer, &size, nil, 0) == 0, size <= buffer.count else { return [] }
        return Self.arguments(in: buffer[..<size])
    }

    /// Layout: count of arguments, path of the executable, padding of zeros, arguments, environment. Reading stops before the
    /// environment, which often has secrets.
    static func arguments(in block: ArraySlice<UInt8>) -> [String] {
        let header = MemoryLayout<Int32>.size
        guard block.count > header else { return [] }
        let count = block.prefix(header).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        var rest = block.dropFirst(header).drop { $0 != 0 }.drop { $0 == 0 }
        var arguments: [String] = []
        while arguments.count < min(count, 64), !rest.isEmpty {
            let argument = rest.prefix { $0 != 0 }
            arguments.append(String(decoding: argument, as: UTF8.self))
            rest = rest.dropFirst(argument.count + 1)
        }
        return arguments
    }

    private static func text(_ bytes: UnsafeRawBufferPointer) -> String { String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }
}
