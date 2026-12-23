import DBCore
import Foundation
import Synchronization

/// A running helper program whose standard error is kept to explain failures. It does not outlive this process.
final class ChildProcess: Sendable {
    private struct State {
        var output = Data()
        var isOutputComplete = false
    }

    private static let maximumOutput = 8192
    private let process: Process
    private let state = Mutex(State())

    init(executable: URL, arguments: [String]) throws(DBError) {
        let guardian = try ProcessGuardian()
        process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = HelperEnvironment.variables()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            // Without a handler to drain it, a chatty process would block on a full pipe.
            if data.isEmpty { handle.readabilityHandler = nil }
            self?.received(data)
        }
        // This also keeps the guardian alive for as long as the process runs.
        process.terminationHandler = { _ in guardian.dismiss() }
        do {
            try process.run()
        } catch {
            guardian.dismiss()
            errors.fileHandleForReading.readabilityHandler = nil
            throw .tunnel("\(executable.lastPathComponent) could not be started.")
        }
        guardian.watch(process.processIdentifier)
    }

    deinit { terminate() }

    var isRunning: Bool { process.isRunning }

    func terminate() {
        if process.isRunning { process.terminate() }
    }

    private func received(_ data: Data) {
        state.withLock { state in
            if data.isEmpty { state.isOutputComplete = true }
            state.output.append(data)
            if state.output.count > Self.maximumOutput { state.output = Data(state.output.suffix(Self.maximumOutput)) }
        }
    }

    /// Whether one of the last lines that the process wrote ends with `text`.
    func hasReported(_ text: String) -> Bool {
        let output = String(decoding: state.withLock { $0.output }, as: UTF8.self)
        return output.split(whereSeparator: \.isNewline).contains { $0.hasSuffix(text) }
    }

    /// The last output may arrive slightly after the exit.
    func waitForOutput() async {
        for _ in 0..<50 where !state.withLock({ $0.isOutputComplete }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The last lines that the process wrote, or `fallback` if it wrote nothing.
    func failureMessage(_ host: String, _ fallback: String) -> String {
        let text = String(decoding: state.withLock { $0.output }, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline).map { ServerText.clean($0, limit: 300) }.filter { !$0.isEmpty }
        return "The SSH tunnel through “\(host)” failed: " + (lines.isEmpty ? fallback : lines.suffix(4).joined(separator: " "))
    }

    /// Whether the process itself has a TCP socket listening on `port`.
    func isListening(on port: Int) -> Bool {
        let pid = process.processIdentifier
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: 256)
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
        return descriptors.prefix(max(0, Int(size)) / stride).contains { descriptor in
            guard descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { return false }
            var info = socket_fdinfo()
            let expected = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, expected) == expected,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP), info.psi.soi_proto.pri_tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { return false }
            let local = info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport
            return Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: local))) == port
        }
    }
}
