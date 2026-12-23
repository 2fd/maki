import DBCore
import Foundation
import System
import Testing

@Suite struct DumpFilesTests {
    /// A file with these bytes and no name.
    /// - Parameter mode: Of the descriptor that `body` gets. The wrong one makes the disk fail.
    private func withFile<Result>(_ bytes: Data = Data(), _ mode: FileDescriptor.AccessMode = .readWrite, _ body: (FileDescriptor) throws -> Result) throws -> Result {
        // `temporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
        var template = Array("\(ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())/dump-XXXXXX".utf8CString)
        let number = mkstemp(&template)
        guard number >= 0 else { throw Errno(rawValue: errno) }
        defer { unlink(template) }
        try FileDescriptor(rawValue: number).closeAfter { _ = try FileDescriptor(rawValue: number).writeAll(bytes) }
        let file = try FileDescriptor.open(FilePath(platformString: template), mode)
        return try file.closeAfter { try body(file) }
    }

    private func contents(of file: FileDescriptor) throws -> Data {
        let reader = try DumpReader(file)
        var data = Data()
        while true {
            let part = try reader.read(upTo: 1 << 20)
            if part.isEmpty { return data }
            data.append(part)
        }
    }

    private func message(_ body: () throws -> Void) -> String? {
        do {
            try body()
        } catch DBError.file(let message) {
            return message
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        return nil
    }

    // MARK: Writer

    @Test func writesEverythingInOrder() throws {
        try withFile { file in
            let writer = DumpWriter(file)
            var expected = Data()
            // Around the size of the buffer, and much more than it.
            for (index, count) in [0, 1, 10, 262_143, 1, 262_144, 262_145, 3, 1_500_000, 7].enumerated() {
                let data = Data(repeating: UInt8(index), count: count)
                expected.append(data)
                try writer.write(data)
                #expect(writer.bytes == Int64(expected.count))
            }
            try writer.write("é\n")
            expected.append(contentsOf: Array("é\n".utf8))
            try writer.flush()
            #expect(writer.bytes == Int64(expected.count))
            #expect(try contents(of: file) == expected)
        }
    }

    @Test func keepsSmallWritesUntilTheFlush() throws {
        try withFile { file in
            let writer = DumpWriter(file)
            try writer.write("abc")
            #expect(writer.bytes == 3)
            #expect(try DumpReader(file).size == 0)
            try writer.flush()
            try writer.flush()
            #expect(try contents(of: file) == Data("abc".utf8))
        }
    }

    @Test func acceptsASliceOfOtherData() throws {
        try withFile { file in
            let writer = DumpWriter(file)
            try writer.write(Data("0123456789".utf8)[3..<6])
            try writer.write(Data(repeating: 1, count: 600_000)[100_000..<500_000])
            try writer.flush()
            #expect(try contents(of: file) == Data("345".utf8) + Data(repeating: 1, count: 400_000))
        }
    }

    /// Part of the data may be in the file, so a write that works later would leave a broken dump that looks complete.
    @Test func anErrorIsForEver() throws {
        try withFile(Data(), .readOnly) { file in
            let writer = DumpWriter(file)
            try writer.write("abc")
            let first = message { try writer.flush() }
            #expect(first?.hasPrefix("The file could not be written: ") == true)
            #expect(first?.contains("operation couldn’t") == false)
            #expect(message { try writer.write("d") } == first)
            #expect(message { try writer.flush() } == first)
        }
    }

    @Test func doesNotCloseTheFile() throws {
        try withFile { file in
            do {
                let writer = DumpWriter(file)
                try writer.write("a")
                try writer.flush()
            }
            try file.writeAll("b".utf8)
            #expect(try contents(of: file) == Data("ab".utf8))
        }
    }

    // MARK: Reader

    @Test func onlyReadsRegularFiles() throws {
        let folder = try FileDescriptor.open("/", .readOnly)
        let device = try FileDescriptor.open("/dev/null", .readOnly)
        let pipe = try FileDescriptor.pipe()
        for file in [folder, device, pipe.readEnd, FileDescriptor(rawValue: -1)] {
            #expect(message { _ = try DumpReader(file) } == "It is not a regular file.")
        }
        for file in [folder, device, pipe.readEnd, pipe.writeEnd] { try file.close() }
    }

    @Test func readsInPiecesUpToTheEnd() throws {
        try withFile(Data("0123456789".utf8)) { file in
            let reader = try DumpReader(file)
            #expect(reader.size == 10)
            #expect(try reader.read(upTo: 4) == Data("0123".utf8))
            #expect(reader.offset == 4)
            #expect(try reader.read(upTo: 0).isEmpty)
            #expect(try reader.read(upTo: -5).isEmpty)
            #expect(try reader.read(upTo: .max) == Data("456789".utf8))
            #expect(try reader.read(upTo: .max).isEmpty)
            #expect(reader.offset == 10)
        }
    }

    @Test func seeksInsideTheFile() throws {
        try withFile(Data("0123456789".utf8)) { file in
            let reader = try DumpReader(file)
            for (target, offset) in [(3, 3), (-1, 0), (10, 10), (11, 10), (Int64.max, 10), (.min, 0)] as [(Int64, Int64)] {
                reader.seek(to: target)
                #expect(reader.offset == offset)
            }
            reader.seek(to: 8)
            #expect(try reader.read(upTo: 5) == Data("89".utf8))
        }
    }

    /// The position belongs to each reader, and the one of the descriptor does not matter.
    @Test func readersShareTheDescriptor() throws {
        try withFile(Data("0123456789".utf8)) { file in
            let first = try DumpReader(file), second = try DumpReader(file)
            #expect(try first.read(exactly: 3) == Data("012".utf8))
            #expect(try second.read(exactly: 5) == Data("01234".utf8))
            try file.seek(offset: 9, from: .start)
            #expect(try first.read(exactly: 3) == Data("345".utf8))
        }
    }

    @Test func aPieceIsNeverHuge() throws {
        try withFile { file in
            try file.resize(to: 10 << 20)
            let reader = try DumpReader(file)
            #expect(try reader.read(upTo: 9 << 20).count == 4 << 20)
            #expect(try reader.read(exactly: 6 << 20).count == 6 << 20)
            #expect(try reader.read(upTo: 1).isEmpty)
        }
    }

    @Test func readsAnExactCountOrFails() throws {
        try withFile(Data("0123456789".utf8)) { file in
            let reader = try DumpReader(file)
            #expect(try reader.read(exactly: 0).isEmpty)
            #expect(try reader.read(exactly: 7) == Data("0123456".utf8))
            for count in [4, 1 << 40, .max] {
                #expect(message { _ = try reader.read(exactly: count) } == "The file is cut: it ends before it should.")
                #expect(reader.offset == 7)
            }
            #expect(try reader.read(exactly: 3) == Data("789".utf8))
        }
    }

    @Test func aFileThatChangesDoesNotChangeItsSize() throws {
        try withFile(Data("0123456789".utf8)) { file in
            let reader = try DumpReader(file)
            try file.seek(offset: 0, from: .end)
            try file.writeAll("more".utf8)
            #expect(try reader.read(upTo: 100).count == 10)
            #expect(try reader.read(upTo: 100).isEmpty)
            reader.seek(to: 0)
            try file.resize(to: 4)
            #expect(message { _ = try reader.read(exactly: 10) } == "The file is cut: it ends before it should.")
        }
    }

    @Test func explainsAnErrorOfTheDisk() throws {
        let text = try withFile(Data("0123".utf8), .writeOnly) { file in message { _ = try DumpReader(file).read(upTo: 4) } }
        #expect(text?.hasPrefix("The file could not be read: ") == true)
        #expect(text?.contains("operation couldn’t") == false)
    }
}
