import DBCore
import Foundation
import System

/// Writes rows to a file next to the chosen one, and puts it in place only when it is complete.
///
/// The columns of the first rows are the ones of the file, and the values of the later rows go to them by name. Documents can bring
/// more: then the first line of a CSV and the rows before that point are completed at the end.
actor RowFile {
    private let url: URL
    private let format: ExportFormat
    private let options: ExportOptions
    private var writer: Writer?
    private static let permissions: FilePermissions = [.ownerReadWrite, .groupRead, .otherRead]

    private struct Writer {
        var exporter: ResultExporter
        var columns: [ResultColumn]
        let file: PartialFile
        /// Bytes in the file.
        var length = 0
        /// Bytes of the first line.
        let headerLength: Int
        /// Where the rows start to have that many columns. More than one when columns appeared later.
        var widths: [(offset: Int, count: Int)]

        mutating func write(_ output: inout Buffer) throws {
            length += output.bytes.count
            try output.flush(to: file)
        }
    }

    init(url: URL, format: ExportFormat, options: ExportOptions) {
        (self.url, self.format, self.options) = (url, format, options)
    }

    func append(_ result: ResultSet) throws {
        if case .insert = format { try result.checkIsExact() }
        var output = Buffer()
        var writer: Writer
        if let started = self.writer { writer = started } else { writer = try start(with: result.columns, &output) }
        let positions = try positions(of: result, in: &writer)
        for (index, row) in result.rows.enumerated() {
            let document = result.documents.flatMap { $0.indices.contains(index) ? $0[index] : nil }
            let values = positions.map { positions in positions.map { position in position.flatMap { row.indices.contains($0) ? row[$0] : nil } ?? .null } } ?? row
            try writer.exporter.write(values, document: document, to: &output)
            if output.bytes.count > 1 << 20 { try writer.write(&output) }
        }
        try writer.write(&output)
        self.writer = writer
    }

    private func start(with columns: [ResultColumn], _ output: inout Buffer) throws -> Writer {
        let file = try PartialFile(for: url, permissions: Self.permissions)
        var exporter = ResultExporter(format: format, columns: columns, options: options)
        exporter.begin(to: &output)
        let writer = Writer(exporter: exporter, columns: columns, file: file, headerLength: output.bytes.count, widths: [(output.bytes.count, columns.count)])
        self.writer = writer
        return writer
    }

    /// Where each column of the file is in these rows, or `nil` when they are the same ones.
    private func positions(of result: ResultSet, in writer: inout Writer) throws -> [Int?]? {
        let names = result.columns.map(\.name)
        guard names != writer.columns.map(\.name) else { return nil }
        // Each answer brings the fields of its documents. A table has always the same ones.
        guard result.documents != nil else { throw Failure("The columns of the table changed while it was exported. Refresh the table and export it again.") }
        let known = Set(writer.columns.map(\.name)), new = result.columns.filter { !known.contains($0.name) }
        if !new.isEmpty {
            writer.columns += new
            if format == .csv {
                writer.exporter = ResultExporter(format: format, columns: writer.columns, options: options)
                writer.widths.append((writer.length, writer.columns.count))
            }
        }
        let places = Dictionary(names.enumerated().map { ($1, $0) }) { first, _ in first }
        return writer.columns.map { places[$0.name] }
    }

    func finish() throws {
        guard var writer else { return }
        var output = Buffer()
        writer.exporter.finish(to: &output)
        try writer.write(&output)
        let file = writer.widths.count > 1 ? try completed(writer) : writer.file
        do { try file.moveInPlace() } catch {
            file.discard()
            throw error
        }
        self.writer = nil
    }

    /// The same rows with all the columns that appeared, and their names in the first line.
    private func completed(_ writer: Writer) throws -> PartialFile {
        let new = try PartialFile(for: url, permissions: Self.permissions)
        do {
            var output = Buffer()
            ResultExporter(format: format, columns: writer.columns, options: options).writeHeader(to: &output)
            let source = try FileHandle(forReadingFrom: writer.file.url)
            defer { try? source.close() }
            try source.seek(toOffset: UInt64(writer.headerLength))
            var offset = writer.headerLength, isQuoted = false, segment = 0
            while let chunk = try source.read(upToCount: 1 << 20), !chunk.isEmpty {
                try Task.checkCancellation()
                chunk.withUnsafeBytes { bytes in
                    var copied = 0
                    for (index, byte) in bytes.enumerated() {
                        // A line break inside of quotes is part of a value. The others are CR LF.
                        if byte == UInt8(ascii: "\"") { isQuoted.toggle() }
                        guard byte == UInt8(ascii: "\r"), !isQuoted else { continue }
                        while segment + 1 < writer.widths.count, offset + index >= writer.widths[segment + 1].offset { segment += 1 }
                        output.bytes.append(contentsOf: bytes[copied..<index])
                        output.bytes.append(contentsOf: repeatElement(UInt8(ascii: ","), count: writer.columns.count - writer.widths[segment].count))
                        copied = index
                    }
                    output.bytes.append(contentsOf: bytes[copied...])
                }
                offset += chunk.count
                try output.flush(to: new)
            }
            try output.flush(to: new)
        } catch {
            new.discard()
            throw error
        }
        writer.file.discard()
        return new
    }

    /// Leaves no trace.
    func discard() {
        writer?.file.discard()
        writer = nil
    }
}

private extension ResultExporter {
    func writeHeader(to output: inout some TextOutputStream) {
        var copy = self
        copy.begin(to: &output)
    }
}

private struct Buffer: TextOutputStream {
    var bytes = Data()
    mutating func write(_ string: String) { bytes.append(contentsOf: string.utf8) }

    mutating func flush(to file: PartialFile) throws {
        try file.write(bytes)
        bytes.removeAll(keepingCapacity: true)
    }
}
