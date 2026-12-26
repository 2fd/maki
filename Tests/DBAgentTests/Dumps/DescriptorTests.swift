import DBCore
import Darwin
import Foundation
import System
import Testing
@testable import DBAgent

/// D11: open files that travel through the socket.
struct DescriptorTests {
    @Test func aFileArrivesWithItsMessage() async throws {
        let (a, b) = connectedPair()
        let sender = FrameChannel(owning: a), receiver = FrameChannel(owning: b)
        let file = try TemporaryFile("contents")
        try await sender.send(Data("one".utf8))
        try await sender.send(Data("two".utf8), with: FileDescriptor(rawValue: file.descriptor))
        try await sender.send(Data("three".utf8))

        let first = try await receiver.receiveFrame(), second = try await receiver.receiveFrame(), third = try await receiver.receiveFrame()
        #expect([first, second, third].map(\.fileCount) == [0, 1, 0])
        #expect([first, second, third].map { String(decoding: $0.body, as: UTF8.self) } == ["one", "two", "three"])
        let received = try #require(second.file?.file.rawValue)
        #expect(received != file.descriptor)
        #expect(fcntl(received, F_GETFD) == FD_CLOEXEC)
        var buffer = [UInt8](repeating: 0, count: 20)
        #expect(pread(received, &buffer, 20, 0) == 8)
    }

    /// The buffer of the socket has room for some bytes, but not for the descriptor.
    @Test func aFileWaitsForItsTurn() async throws {
        let (a, b) = connectedPair()
        let sender = FrameChannel(owning: a), receiver = FrameChannel(owning: b)
        let file = try TemporaryFile()
        let sending = Task {
            try await sender.send(Data(count: FrameChannel.maximumFrame))
            try await sender.send(Data(count: FrameChannel.maximumFrame), with: FileDescriptor(rawValue: file.descriptor))
        }
        // By then the first one fills the buffer.
        try await Task.sleep(for: .milliseconds(20))
        #expect(try await receiver.receiveFrame().fileCount == 0)
        #expect(try await receiver.receiveFrame().fileCount == 1)
        try await sending.value
    }

    /// 254 is the most that macOS accepts in one message.
    @Test(arguments: [1, 2, 60, 254]) func onlyTheFirstOneIsKept(_ count: Int) async throws {
        let (a, b) = connectedPair()
        defer { close(a) }
        let receiver = FrameChannel(owning: b), witness = Witness(), file = try TemporaryFile()
        var room = Int32(256 * 1024)
        setsockopt(a, SOL_SOCKET, SO_SNDBUF, &room, socklen_t(MemoryLayout<Int32>.size))
        // The file goes first, and there are more with each byte.
        for (index, byte) in framed("body").enumerated() {
            let extra = Array(repeating: witness.writing, count: count - 1)
            #expect(sendRaw([byte], with: [index == 0 ? file.descriptor : witness.writing] + extra, on: a) == 1)
        }
        close(witness.writing)
        let frame = try await receiver.receiveFrame()
        #expect(String(decoding: frame.body, as: UTF8.self) == "body")
        #expect(frame.fileCount == count * 8)
        try await eventually("they are closed") { witness.isAlone }
        #expect(sendRaw([0], with: Array(repeating: file.descriptor, count: 255), on: a) == -1)
    }

    /// `recv` would leave them open, and nobody would know their numbers.
    @Test func filesThatNobodyExpectsAreClosed() async throws {
        let (a, b) = connectedPair()
        let receiver = FrameChannel(owning: b), witness = Witness()
        sendRaw(framed("one"), with: Array(repeating: witness.writing, count: 100), on: a)
        // This one is cut.
        sendRaw([0, 0, 0, 9, 1], with: [witness.writing, witness.writing], on: a)
        close(witness.writing)
        #expect(try await receiver.receive() == Data("one".utf8))
        close(a)
        await #expect(throws: ChannelError.disconnected) { try await receiver.receive() }
        try await eventually("they are closed") { witness.isAlone }
    }

    /// What was sent and nobody read goes away with the socket.
    @Test func filesInTheSocketGoAwayWithIt() async throws {
        let (a, b) = connectedPair(), witness = Witness()
        do {
            let receiver = FrameChannel(owning: b)
            sendRaw(framed("one"), with: [witness.writing, witness.writing], on: a)
            close(witness.writing)
            await receiver.waitForEnd()
        }
        close(a)
        try await eventually("they are closed") { witness.isAlone }
    }

    // MARK: The server

    private func send(_ json: String, with descriptors: [Int32], to harness: Harness) async throws -> AgentError {
        let client = await ServerTests.RawClient(harness)
        try await client.greet()
        #expect(sendRaw(framed(json), with: descriptors, on: client.channel.descriptor) > 0)
        let error = try await client.error()
        await client.expectClosed()
        return error
    }

    @Test(arguments: [#"{"type":"dump","connection":"shop"}"#, #"{"type":"restore","connection":"shop"}"#])
    func aTransferNeedsExactlyOneFile(_ json: String) async throws {
        let harness = Harness([Harness.writable]), file = try TemporaryFile(), witness = Witness()
        let none = await ServerTests.RawClient(harness)
        try await none.greet()
        try await none.send(json)
        #expect(try await none.error() == AgentError(.malformedRequest, "This request must come with one open file, and it has 0."))
        let error = try await send(json, with: [file.descriptor, witness.writing, witness.writing], to: harness)
        #expect(error.message == "This request must come with one open file, and it has 3.")
        close(witness.writing)
        try await eventually("they are closed") { witness.isAlone }
        try await harness.expectNothingRan()
        #expect(harness.audit.records.isEmpty)
    }

    @Test(arguments: [
        #"{"type":"query","connection":"shop","statement":"SELECT 1"}"#, #"{"type":"schema","connection":"shop"}"#, #"{"type":"status"}"#, #"{"type":"connections"}"#,
    ])
    func theOtherRequestsCannotHaveOne(_ json: String) async throws {
        let harness = Harness(), file = try TemporaryFile()
        #expect(try await send(json, with: [file.descriptor], to: harness) == AgentError(.malformedRequest, "This request cannot come with an open file."))
        try await harness.expectNothingRan()
    }

    /// In the greeting, in a message that is not valid, and after the request.
    @Test func noPathLeavesADescriptorOpen() async throws {
        let harness = Harness([Harness.writable]), witness = Witness(), extra = witness.writing
        for json in ["{", #"{"type":"dump"}"#, #"{"type":"dump","connection":"shop"}"#, #"{"type":"query","connection":"shop","statement":"SELECT 1"}"#] {
            _ = try await send(json, with: Array(repeating: extra, count: 5), to: harness)
        }
        let greeting = await ServerTests.RawClient(harness)
        #expect(sendRaw(framed(#"{"type":"hello","version":4}"#), with: [extra, extra], on: greeting.channel.descriptor) > 0)
        guard case .hello = try await greeting.receive() else { throw NeverHappened(description: "The server did not greet") }
        #expect(sendRaw(framed(#"{"type":"query","connection":"shop","statement":"SELECT 1"}"#), with: [], on: greeting.channel.descriptor) > 0)
        _ = try await harness.authority.window.question()
        #expect(sendRaw([0, 0], with: [extra, extra], on: greeting.channel.descriptor) > 0)
        while (try? await greeting.receive()) != nil {}
        close(extra)
        try await eventually("all of them are closed") { witness.isAlone }
    }

    // MARK: What the file has to be

    @Test func onlyRegularFilesAreAccepted() async throws {
        let harness = Harness([Harness.writable]), folder = TemporaryFolder().create(), pipe = Witness()
        let device = open("/dev/null", O_RDWR), directory = open(folder.path, O_RDONLY), (near, far) = connectedPair()
        defer { for descriptor in [device, directory, near, far] { close(descriptor) } }
        for descriptor in [device, directory, near, pipe.reading] {
            let file = FileDescriptor(rawValue: descriptor)
            let expected = AgentError(.invalidFile, "The file must be a regular one, not a folder, a pipe or a device.")
            #expect(await failure { try await harness.dump(to: file) } == expected)
            #expect(await failure { try await harness.restore(from: file) } == expected)
        }
        try await harness.expectNothingRan()
    }

    @Test func theFileMustBeOpenForItsUse() async throws {
        let harness = Harness([Harness.writable]), folder = TemporaryFolder().create()
        harness.authority.approveAll()
        let path = folder.path + "file"
        let reading = try OpenFile(path, "", O_RDONLY), writing = try OpenFile(path, nil, O_WRONLY), both = try OpenFile(path, nil, O_RDWR), events = try OpenFile(path, nil, O_EVTONLY)
        #expect(await failure { try await harness.dump(to: reading.file) } == AgentError(.invalidFile, "The file is not open for writing."))
        #expect(await failure { try await harness.dump(to: events.file) } == AgentError(.invalidFile, "The file is not open for writing."))
        #expect(await failure { try await harness.restore(from: writing.file) } == AgentError(.invalidFile, "The file is not open for reading."))
        #expect(await failure { try await harness.restore(from: events.file) } == AgentError(.invalidFile, "The file is not open for reading."))
        try await harness.expectNothingRan()
        _ = try await harness.restore(from: both.file)
        _ = try await harness.dump(to: both.file)
    }

    @Test func aDumpDoesNotTouchAFileWithContents() async throws {
        let harness = Harness(), folder = TemporaryFolder().create()
        let file = try OpenFile(folder.path + "notes", "mine", O_WRONLY)
        #expect(await failure { try await harness.dump(to: file.file) } == AgentError(.invalidFile, "The file for a dump must be empty."))
        #expect(file.contents == "mine")
    }

    /// The kernel remembers the last name of a file, and by now another file can have it.
    @Test func aFileWithoutANameIsRefused() async throws {
        let harness = Harness([Harness.writable]), folder = TemporaryFolder().create()
        let file = try OpenFile(folder.path + "file", "", O_RDWR)
        unlink(file.path)
        try Data().write(to: URL(filePath: file.path))
        let expected = AgentError(.invalidFile, "The file was moved or deleted while it was open.")
        #expect(await failure { try await harness.dump(to: file.file) } == expected)
        #expect(await failure { try await harness.restore(from: file.file) } == expected)
    }
}
