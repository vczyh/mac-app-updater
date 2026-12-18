import Darwin
import Foundation
import MacAppUpdaterCore
import Testing

struct ChannelTests {
    private func connection() throws -> (Channel, FileHandle) {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw POSIXError(.EIO) }
        let peer = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        let channel = try Channel(taking: pair[0])
        #expect(fcntl(pair[0], F_GETFD) & FD_CLOEXEC != 0)
        return (channel, peer)
    }

    @Test func splitFramesAndCoalescedFrames() throws {
        let (channel, peer) = try connection()
        let id = UUID()
        var message = Message(.install, id)
        message.detail = String(repeating: "x", count: 3000)
        let first = try JSONEncoder().encode(message)
        let next = try JSONEncoder().encode(Message(.prepared, id))
        try peer.write(contentsOf: first.prefix(5))
        try peer.write(contentsOf: first.dropFirst(5) + Data([10]) + next + Data([10]))
        #expect(try channel.receive(token: id, until: .now + .seconds(1)).detail == message.detail)
        #expect(try channel.receive(token: id, until: .now + .seconds(1)).type == .prepared)
    }

    @Test func rejectsWrongTokenVersionAndOversizedMessages() throws {
        let id = UUID()
        let other = try JSONEncoder().encode(Message(.ready, UUID()))
        let incompatible = Data("{\"type\":\"ready\",\"protocolVersion\":2,\"token\":\"\(id)\"}".utf8)
        for payload in [other, incompatible, Data(repeating: 65, count: 8193), Data("invalid".utf8)] {
            let (channel, peer) = try connection()
            // The invalid frame can exceed the kernel's socket buffer.
            DispatchQueue.global().async {
                try? peer.write(contentsOf: payload + Data([10]))
            }
            #expect(throws: Channel.Failure.invalid) {
                try channel.receive(token: id, until: .now + .seconds(1))
            }
        }
    }

    @Test func deadlineAndDisconnectDoNotBlockOrRaiseSIGPIPE() throws {
        let (channel, peer) = try connection()
        #expect(throws: Channel.Failure.timeout) {
            try channel.receive(token: UUID(), until: .now + .milliseconds(20))
        }
        try peer.close()
        #expect(throws: Channel.Failure.disconnected) {
            try channel.receive(token: UUID(), until: .now + .seconds(1))
        }
        #expect(throws: Channel.Failure.disconnected) {
            try channel.send(Message(.proceed, UUID()))
        }
    }
}
