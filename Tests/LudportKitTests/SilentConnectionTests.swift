#if canImport(Network)
import Foundation
import Network
import Testing
@testable import LudportKit

/// A connection that dies without a word: the socket stays open, but nobody answers. Runs the real URLSession socket
/// against WebSocket servers inside the test, with pings every 0.3 seconds instead of 15.
@MainActor @Suite struct SilentConnectionTests {
    static let pingEvery: UInt64 = 300_000_000

    @Test func aSilentConnectionIsNoticedAndTheRoomComesBack() async throws {
        let silent = try await LocalServer.start(answersPings: false)
        let healthy = try await LocalServer.start(answersPings: true)
        defer { silent.stop(); healthy.stop() }
        let t = LocalTransport([silent.url, healthy.url])
        let room = try await Ludport.Room.join(transport: t, room: "R", updateHz: nil)
        room.backoff = Backoff(base: 0.001, cap: 0.001)
        var reconnects = 0
        room.on { if case .reconnecting = $0 { reconnects += 1 } }
        #expect(room.connection == .connected)

        await eventually("the room left the silent connection", timeout: 5) { t.opened == 2 }
        await eventually("connected again", timeout: 5) { room.connection == .connected }

        // Ten more ping rounds on a server that answers: the room stays where it is.
        try await Task.sleep(nanoseconds: Self.pingEvery * 10)
        #expect(room.connection == .connected)
        #expect(reconnects == 1)
        #expect(t.opened == 2)
        room.leave()
    }

    @Test func aClosedSocketStopsPinging() async throws {
        let server = try await LocalServer.start(answersPings: true)
        defer { server.stop() }
        weak var released: URLSessionRoomSocket?
        do {
            let s = URLSessionRoomSocket(session: .shared, url: server.url, pingEvery: Self.pingEvery)
            released = s
            s.cancel(.normalClosure)
        }
        await eventually("the socket is released", timeout: 2) { released == nil }
    }
}

/// Hands out the given servers in order; the last one is used for every later connection.
@MainActor
private final class LocalTransport: RoomTransport {
    private let urls: [URL]
    private(set) var opened = 0

    init(_ urls: [URL]) { self.urls = urls }

    func requestTicket(room: String?) async throws -> Ticket {
        Ticket(token: "tok", wsUrl: urls[min(opened, urls.count - 1)], room: room, region: nil)
    }

    func openSocket(_ url: URL) -> RoomSocket {
        opened += 1
        return URLSessionRoomSocket(session: .shared, url: url, pingEvery: SilentConnectionTests.pingEvery)
    }
}

/// A WebSocket server on this machine that welcomes everyone who says hello and then says nothing more.
@MainActor
private final class LocalServer {
    private let listener: NWListener
    private let answersPings: Bool
    private var connections: [NWConnection] = []

    var url: URL { URL(string: "ws://127.0.0.1:\(listener.port!.rawValue)/")! }

    static func start(answersPings: Bool) async throws -> LocalServer {
        let server = try LocalServer(answersPings: answersPings)
        await eventually("the local server listens", timeout: 5) { (server.listener.port?.rawValue ?? 0) != 0 }
        return server
    }

    private init(answersPings: Bool) throws {
        self.answersPings = answersPings
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = answersPings
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.accept(connection) }
        }
        listener.start(queue: .main)
    }

    private func accept(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: .main)
        read(connection, welcomed: false)
    }

    private func read(_ connection: NWConnection, welcomed: Bool) {
        connection.receiveMessage { [weak self] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self, error == nil else { return }
                let isHello = !welcomed && data?.isEmpty == false
                if isHello {
                    let context = NWConnection.ContentContext(
                        identifier: "welcome", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
                    connection.send(content: WireText.server(Frames.welcome()), contentContext: context, completion: .idempotent)
                }
                // The silent server reads nothing more, so it doesn't answer a close message either.
                if isHello, !self.answersPings { return }
                self.read(connection, welcomed: welcomed || isHello)
            }
        }
    }

    func stop() {
        listener.cancel()
        for c in connections { c.cancel() }
    }
}
#endif
