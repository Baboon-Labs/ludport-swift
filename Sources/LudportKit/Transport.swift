import Foundation

// The network a room uses: a ticket from POST /v1/join, then a WebSocket. Production uses URLSession; the tests use
// in-process fakes to drive exact timings (late answers, failed sends, cancellation) without a server.

/// A single-use ticket from POST /v1/join.
struct Ticket: Sendable {
    let token: String
    let wsUrl: URL
    let room: String?
    let region: Ludport.Region?
    /// Alone for this many seconds, the player looks for a room farther away (the game's `widenAfterSeconds`).
    var widenAfterSeconds: Int?
}

/// The answer to a lone player who asks for a room farther away.
struct WiderRoom: Decodable, Sendable {
    let room: String?
    let askAgainSeconds: Int?
}

@MainActor
protocol RoomTransport: AnyObject {
    /// Asks for a new single-use ticket. Called for the first join and again for every reconnect.
    func requestTicket(room: String?) async throws -> Ticket
    /// The same for a player on the way to a room farther away: if it is full by now, another open room will do.
    func requestTicket(movingTo room: String) async throws -> Ticket
    /// Is there a room with somebody in it for a player who is alone in this one? Nil: no answer.
    func findWider(than room: String) async -> WiderRoom?
    /// Opens a WebSocket to a ticket's `wsUrl`.
    func openSocket(_ url: URL) -> RoomSocket
}

extension RoomTransport {
    func requestTicket(movingTo room: String) async throws -> Ticket { try await requestTicket(room: room) }
    func findWider(than room: String) async -> WiderRoom? { nil }
}

@MainActor
protocol RoomSocket: AnyObject {
    /// Queues a frame. Frames are delivered in the order they are queued. `completion` runs on the main actor.
    func send(_ frame: Data, completion: @escaping @MainActor (Error?) -> Void)
    /// The next frame from the server; throws when the connection ends.
    func receive() async throws -> Data
    /// Closes the connection. Pending `receive()` calls throw.
    func cancel(_ code: URLSessionWebSocketTask.CloseCode)
}

/// RoomSocket over URLSessionWebSocketTask.
@MainActor
final class URLSessionRoomSocket: RoomSocket {
    /// Between pings; a pong that hasn't come by the next one means the connection is gone. Without this a network
    /// that disappears silently (Wi-Fi out of range, a switch to mobile data) leaves the room looking connected for
    /// minutes, because nothing on the socket fails until the system gives up.
    static let defaultPingEvery: UInt64 = 15_000_000_000

    private let task: URLSessionWebSocketTask
    private var pinger: Task<Void, Never>?
    private var awaitingPong = false
    private var receiver: CheckedContinuation<Data, Error>?
    private var cancelled = false

    /// `pingEvery` is in nanoseconds; only the tests pass their own.
    init(session: URLSession, url: URL, pingEvery: UInt64 = URLSessionRoomSocket.defaultPingEvery) {
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 1 << 20
        task.resume()
        pinger = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pingEvery)
                guard !Task.isCancelled, let self else { return }
                self.checkAlive()
            }
        }
    }

    deinit { pinger?.cancel() }

    /// Ends a connection whose last ping was never answered, so `receive()` throws and the room reconnects.
    private func checkAlive() {
        if awaitingPong {
            cancel(.abnormalClosure)
            return
        }
        awaitingPong = true
        task.sendPing { [weak self] error in
            guard error == nil else { return }
            Task { @MainActor [weak self] in self?.awaitingPong = false }
        }
    }

    func send(_ frame: Data, completion: @escaping @MainActor (Error?) -> Void) {
        task.send(.data(frame)) { error in
            Task { @MainActor in completion(error) }
        }
    }

    /// One caller at a time. `cancel` ends a waiting call itself: in apps built with an old SDK (seen with macOS 12)
    /// URLSession never reports a task that was cancelled here, and the room would look connected forever.
    func receive() async throws -> Data {
        guard !cancelled else { throw URLError(.networkConnectionLost) }
        return try await withCheckedThrowingContinuation { c in
            receiver = c
            task.receive { [weak self] result in
                Task { @MainActor [weak self] in self?.received(result) }
            }
        }
    }

    private func received(_ result: Result<URLSessionWebSocketTask.Message, Error>) {
        guard let c = receiver else { return }
        receiver = nil
        c.resume(with: result.map {
            switch $0 {
            case .data(let d): return d
            case .string(let s): return Data(s.utf8)
            @unknown default: return Data()
            }
        })
    }

    func cancel(_ code: URLSessionWebSocketTask.CloseCode) {
        cancelled = true
        pinger?.cancel()
        task.cancel(with: code, reason: nil)
        receiver?.resume(throwing: URLError(.networkConnectionLost))
        receiver = nil
    }
}

/// The client's view of the server's message and byte budgets (token buckets), used to pace state restored after a
/// reconnect. It allows 2 seconds' worth of bytes at once (the server allows 4), so frames sent during the
/// handshake never push the connection over.
struct SendBudget {
    private var messagesPerSecond: Double = 30
    private var messageCapacity: Double = 30
    private var messages: Double = 30
    private var bytesPerSecond: Double?
    private var byteCapacity: Double = 0
    private var bytes: Double = 0
    private var at: Double = 0

    init() {}

    init(limits: Ludport.Limits?, frameLimit: Int, now: Double) {
        let mps = Double(max(1, limits?.maxMessagesPerSecond ?? 30))
        messagesPerSecond = mps
        messageCapacity = mps
        messages = mps
        if let b = limits?.maxBytesPerSecond, b > 0 {
            bytesPerSecond = Double(b)
            byteCapacity = max(Double(b) * 2, Double(frameLimit))
            bytes = byteCapacity
        }
        at = now
    }

    private mutating func refill(_ now: Double) {
        let dt = max(0, now - at)
        at = max(at, now)
        messages = min(messageCapacity, messages + dt * messagesPerSecond)
        if let r = bytesPerSecond { bytes = min(byteCapacity, bytes + dt * r) }
    }

    /// Seconds until a frame of `n` bytes fits the budget (0: now).
    mutating func wait(bytes n: Int, now: Double) -> Double {
        refill(now)
        var w = messages >= 1 ? 0 : (1 - messages) / messagesPerSecond
        if let r = bytesPerSecond, bytes < Double(n) { w = max(w, (Double(n) - bytes) / r) }
        return w
    }

    mutating func spend(bytes n: Int, now: Double) {
        refill(now)
        messages -= 1
        if bytesPerSecond != nil { bytes -= Double(n) }
    }
}
