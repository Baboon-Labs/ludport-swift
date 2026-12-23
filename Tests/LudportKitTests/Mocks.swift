import Foundation
import Testing
@testable import LudportKit

/// An in-process stand-in for POST /v1/join and the room server's WebSocket. Tests decide when each ticket and each
/// frame arrives, so races (late answers, failed sends, cancellation) play out the same way on every run.
@MainActor
final class MockTransport: RoomTransport {
    /// Answer ticket requests at once. When false, requests wait until `answerTicket` or `failTicket`.
    var autoTicket = true
    /// Errors for the next ticket requests, in order.
    var ticketErrors: [Error] = []
    /// The game's `widenAfterSeconds`, as the join answer says it.
    var widenAfterSeconds: Int?
    /// Answers for a lone player who asks for a room farther away, in order; then "ask again in a second".
    var wider: [WiderRoom?] = []
    private(set) var askedWider: [String] = []
    private(set) var movedTo: [String] = []
    /// Called for every socket opened (for example to answer the hello).
    var onOpen: ((MockSocket) -> Void)?

    private(set) var requestedRooms: [String?] = []
    private(set) var sockets: [MockSocket] = []
    private var waiting: [CheckedContinuation<Ticket, Error>] = []

    var pendingTickets: Int { waiting.count }
    /// Sockets nobody has closed.
    var openSockets: [MockSocket] { sockets.filter { !$0.isClosed } }

    func requestTicket(room: String?) async throws -> Ticket {
        requestedRooms.append(room)
        if !ticketErrors.isEmpty { throw ticketErrors.removeFirst() }
        if autoTicket { return Self.ticket(room, widenAfterSeconds: room == nil ? widenAfterSeconds : nil) }
        return try await withCheckedThrowingContinuation { waiting.append($0) }
    }

    func requestTicket(movingTo room: String) async throws -> Ticket {
        movedTo.append(room)
        return try await requestTicket(room: room)
    }

    func findWider(than room: String) async -> WiderRoom? {
        askedWider.append(room)
        return wider.isEmpty ? WiderRoom(room: nil, askAgainSeconds: 1) : wider.removeFirst()
    }

    func openSocket(_ url: URL) -> RoomSocket {
        let s = MockSocket()
        sockets.append(s)
        onOpen?(s)
        return s
    }

    /// Answers the oldest waiting ticket request.
    func answerTicket(_ room: String? = "R") {
        guard !waiting.isEmpty else { Issue.record("no ticket request is waiting"); return }
        waiting.removeFirst().resume(returning: Self.ticket(room))
    }

    func failTicket(_ error: Error) {
        guard !waiting.isEmpty else { Issue.record("no ticket request is waiting"); return }
        waiting.removeFirst().resume(throwing: error)
    }

    static func ticket(_ room: String?, widenAfterSeconds: Int? = nil) -> Ticket {
        Ticket(token: "tok", wsUrl: URL(string: "wss://room.test/v1/ws")!, room: room, region: nil, widenAfterSeconds: widenAfterSeconds)
    }
}

@MainActor
final class MockSocket: RoomSocket {
    private(set) var sent: [Data] = []
    private(set) var closeCode: URLSessionWebSocketTask.CloseCode?
    /// Sends complete with this error.
    var sendError: Error?
    /// Called for every frame the room sends.
    var onSend: ((JSONValue) -> Void)?

    private var inbox: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var endError: Error?

    var isClosed: Bool { closeCode != nil || endError != nil }
    var sentJSON: [JSONValue] { sent.map(WireText.client) }
    var helloSent: Bool { sentJSON.first?["t"] == "hello" }

    func send(_ frame: Data, completion: @escaping @MainActor (Error?) -> Void) {
        sent.append(frame)
        onSend?(WireText.client(frame))
        let error = sendError
        Task { @MainActor in completion(error) }
    }

    func receive() async throws -> Data {
        if !inbox.isEmpty { return inbox.removeFirst() }
        if let endError { throw endError }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func cancel(_ code: URLSessionWebSocketTask.CloseCode) {
        guard closeCode == nil else { return }
        closeCode = code
        end(URLError(.cancelled))
    }

    /// A message from the server, in JSON text (see WireText).
    func deliver(_ json: String) {
        let frame = WireText.server(json)
        if let w = waiter {
            waiter = nil
            w.resume(returning: frame)
        } else {
            inbox.append(frame)
        }
    }

    /// The server or the network ends the connection.
    func end(_ error: Error = URLError(.networkConnectionLost)) {
        guard endError == nil else { return }
        endError = error
        if let w = waiter {
            waiter = nil
            w.resume(throwing: error)
        }
    }
}

enum Frames {
    static let limits: JSONObject = ["maxPlayers": 8, "maxFrameBytes": 16384, "maxMessagesPerSecond": 30, "maxBytesPerSecond": 8192, "maxStateBytes": 16384]

    static func welcome(you: String = "p_me", room: String = "R", host: String = "p_me", mine: JSONObject = [:],
                        others: [(String, JSONObject)] = [], shared: JSONObject = [:], limits: JSONObject = limits,
                        missed: (ms: Int, events: Int)? = nil) -> String {
        // Written by hand so the players keep the order given (a Swift dictionary has none).
        var players = [#""\#(you)":{"name":"Me","state":\#(JSONValue.object(mine))}"#]
        for (id, state) in others { players.insert(#""\#(id)":{"name":"\#(id)","state":\#(JSONValue.object(state))}"#, at: 0) }
        let gap = missed.map { #""missed":{"ms":\#($0.ms),"events":\#($0.events)},"# } ?? ""
        return #"{\#(gap)"t":"welcome","v":2,"you":"\#(you)","room":"\#(room)","mode":"relay","host":"\#(host)","players":{\#(players.joined(separator: ","))},"shared":\#(JSONValue.object(shared)),"limits":\#(JSONValue.object(limits))}"#
    }

    static func error(_ code: String, fatal: Bool) -> String {
        #"{"t":"error","code":"\#(code)","message":"m","fix":"f","fatal":\#(fatal)}"#
    }
}

/// Waits (up to `timeout` seconds) until `condition` holds; records a failure if it never does.
@MainActor
func eventually(_ what: String, timeout: Double = 2, _ condition: () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > end {
            Issue.record("timed out waiting for: \(what)")
            return
        }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
}

/// Lets queued main-actor work run, then waits a little so anything that should not happen has had the chance.
@MainActor
func settle(_ seconds: Double = 0.05) async {
    for _ in 0..<20 { await Task.yield() }
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}

@MainActor
final class Flag {
    var on: Bool
    init(_ on: Bool) { self.on = on }
}
