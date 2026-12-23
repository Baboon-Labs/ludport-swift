import Foundation
#if canImport(Combine)
import Combine
#endif
#if canImport(UIKit) && (os(iOS) || os(visionOS) || os(tvOS))
import UIKit
#endif

extension Ludport {
    /// A player in the room: `id`, display `name` and their own `state`.
    public struct Player: Sendable, Identifiable, Hashable {
        public let id: String
        public let name: String
        public internal(set) var state: JSONObject
        /// Their connection dropped and the seat is held for them (the game's setting `holdSeatSeconds`).
        public internal(set) var away = false
    }

    /// What a player missed while their connection was gone.
    public struct Reconnected: Sendable, Equatable {
        /// They kept their seat, so nobody saw them leave. False when the others got `.leave` and `.join`: the game holds
        /// no seats (its setting `holdSeatSeconds`), or they were gone for longer.
        public let seatKept: Bool
        /// How long the others saw them away, in ms; 0 when the server hadn't noticed the dropout yet.
        public let awayMs: Int
        /// How many events (`send`) went by while they were away. Events are never sent again. `players` and `shared` are
        /// up to date, so keep anything a returning player must know there.
        public let missedEvents: Int
    }

    /// A one-off event from another player (`room.send`).
    public struct Message: Sendable {
        public let from: String
        public let type: String
        public let data: JSONValue
    }

    /// The room's limits, from the server.
    public struct Limits: Sendable, Equatable {
        public let maxPlayers: Int
        public let maxFrameBytes: Int
        public let maxMessagesPerSecond: Int
        public let maxBytesPerSecond: Int?
        public let maxStateBytes: Int?
    }

    public enum ConnectionState: Sendable, Equatable {
        case connecting
        case connected
        /// Lost the connection and joining again; show players a short "Reconnecting…".
        case reconnecting
        /// Closed while the app is in the background (iOS, visionOS); joins again when it comes back.
        case suspended
        /// Left, or stopped after an error that joining again cannot fix.
        case closed
    }

    /// Everything a room tells the game. Listen with `room.on { event in … }` or `for await event in room.events()`.
    public enum RoomEvent: Sendable {
        /// Anything changed (players, their state, shared state, host).
        case state
        case join(Player)
        /// A player left (their id).
        case leave(String)
        /// The room has a new host (their id), whatever the reason. "" while nobody can be one.
        case host(String)
        /// A player's connection dropped and the seat is held for them: `.back` or `.leave` follows.
        case away(Player)
        case back(Player)
        case message(Message)
        /// A notice (`RATE_LIMITED`…) or a fatal error. Show `playerMessage` to players, `message` and `fix` to developers.
        case error(MultiplayerError)
        /// Connection lost; joining again (attempt number, from 1).
        case reconnecting(attempt: Int)
        /// Connected again. `case .reconnected:` alone matches it too.
        case reconnected(Reconnected)
        /// The player was alone for the game's `widenAfterSeconds` and is now in another room with somebody in it, maybe
        /// in a region farther away. `code`, `region`, `players` and `shared` are the new room's; their own state came along.
        case moved(code: String, region: Region?)
        /// The room is closed for good (`leave()`, or an error that joining again cannot fix).
        case closed
    }

    /// Counts of what a room sent and received (no payloads). Two readings make a `TrafficWindow`.
    public struct TrafficCounts: Sendable, Equatable, Codable {
        public var at: Date = Date()
        /// Game messages sent: setMine, setShared, send and leave (the join handshake is not counted).
        public var sentMessages = 0
        public var sentBytes = 0
        /// setMine patches sent that changed nothing compared with what was last sent. LudportKit drops unchanged
        /// patches before sending, so this stays 0 except after the server refused a frame.
        public var unchangedMine = 0
        public var receivedMessages = 0
        public var receivedBytes = 0
        /// Times the connection was lost and opened again.
        public var reconnects = 0
    }

    /// Rates between two `traffic()` readings, in the shape `run_multiplayer_test` mode `efficiency` expects.
    public struct TrafficWindow: Sendable, Equatable, Codable {
        public let windowMs: Int
        public let messagesOutPerSec: Double
        public let bytesOutPerSec: Double
        public let repeatedUnchangedCount: Int
        public let messagesInPerSec: Double
        public let bytesInPerSec: Double
        public let reconnects: Int

        public init(before: TrafficCounts, after: TrafficCounts) {
            let ms = max(1, Int((after.at.timeIntervalSince(before.at) * 1000).rounded()))
            func perSec(_ n: Int) -> Double { (Double(n) * 1000 * 100 / Double(ms)).rounded() / 100 }
            windowMs = ms
            messagesOutPerSec = perSec(after.sentMessages - before.sentMessages)
            bytesOutPerSec = perSec(after.sentBytes - before.sentBytes)
            repeatedUnchangedCount = after.unchangedMine - before.unchangedMine
            messagesInPerSec = perSec(after.receivedMessages - before.receivedMessages)
            bytesInPerSec = perSec(after.receivedBytes - before.receivedBytes)
            reconnects = after.reconnects - before.reconnects
        }
    }

    /// Stops a listener added with `room.on`.
    @MainActor
    public struct Subscription {
        let cancelAction: @MainActor () -> Void
        public func cancel() { cancelAction() }
    }

    /// A joined room. Everything runs on the main actor, so you can read it from SwiftUI views and SpriteKit scenes.
    /// `Room` is an `ObservableObject`: SwiftUI views that observe it redraw when anything changes.
    @MainActor
    public final class Room: ObservableObject {
        /// Your player id.
        public private(set) var myId = ""
        /// Room code; share it so friends can join the same room with `join(room: code)`.
        public private(set) var code = ""
        /// Player id of the host (the first player; the next one takes over if the host leaves).
        public private(set) var host = ""
        /// State shared by the whole room (round, timer, seed…). Change it with `setShared`.
        public private(set) var shared: JSONObject = [:]
        public private(set) var limits: Limits?
        /// The big world players build together, in games with the setting `map`; nil in others.
        public private(set) var map: RoomMap?
        /// The region hosting this room.
        public private(set) var region: Region?
        public private(set) var connection: ConnectionState = .connecting

        /// Everyone in the room, including you, in join order.
        public var players: [Player] { order.compactMap { byId[$0] } }
        /// Everyone except you.
        public var others: [Player] { players.filter { $0.id != myId } }
        /// Your own player, or nil before joining.
        public var me: Player? { byId[myId] }
        /// One player by id.
        public func player(_ id: String) -> Player? { byId[id] }
        /// True when you are the host.
        public var isHost: Bool { !myId.isEmpty && host == myId }

        private let transport: RoomTransport
        private let interval: Double
        private var order: [String] = []
        private var byId: [String: Player] = [:]
        /// Player ids by the number that stands for them in this connection's frames.
        private var numbers: [UInt8: String] = [:]

        private struct Pending {
            let id: Int
            let continuation: CheckedContinuation<Void, Error>
            let timer: Task<Void, Never>
        }

        private var socket: RoomSocket?
        /// The current connection attempt; anything carrying an older id is stale.
        private var attemptId = 0
        /// The attempt waiting for its welcome, if any.
        private var pending: Pending?
        private var connected = false
        private var closedByUser = false
        private var suspended = false
        private var attempts = 0
        private var reconnectNow = false
        private var reconnectTask: Task<Void, Never>?
        private var reconnectToken = 0
        private var stableTask: Task<Void, Never>?
        private var restore: (mine: JSONObject, shared: JSONObject)?
        /// What the last welcome said this player missed.
        private var missed = Reconnected(seatKept: false, awayMs: 0, missedEvents: 0)
        /// How many seconds to be alone before looking for a room farther away; 0 for never.
        private var widenAfter: Double = 0
        private var aloneTask: Task<Void, Never>?
        private var aloneToken = 0
        /// On the way to a room farther away.
        private var moving = false
        private var outbox: [Data] = []
        private var drainTask: Task<Void, Never>?
        private var mapTask: Task<Void, Never>?
        private var budget = SendBudget()

        private var staged: JSONObject = [:]
        private var lastSentMine: SentState = [:]
        private var uncertainDeletions = false
        private var flushTask: Task<Void, Never>?
        private var counts = TrafficCounts()

        /// Recent movement of the other players, for `smoothed`.
        private var tracks: [String: Track] = [:]
        /// The same for players who send times, for `SmoothOptions.now`.
        private var aheads: [String: Ahead] = [:]
        private var roomClock = RoomClock()
        private var clockTask: Task<Void, Never>?
        private let sendTimes: Bool
        /// With sendTimes: when your newest values were set, and when the ones that went out last were (ms of `clock`).
        private var mineSetAt = 0.0
        private var stampedAt = 0.0
        /// The others know that you stand still: your newest values went out twice, with two times.
        private var atRest = true
        private var restTask: Task<Void, Never>?
        /// With sendTimes: values that stay the same this many ms mean the player stands still.
        private static let restAfter = 60.0
        /// startIn() before the room's time is known: how long, and when it was asked.
        private var startAsked: (wait: Double, at: Double)?

        private var handlers: [UUID: @MainActor (RoomEvent) -> Void] = [:]
        private var streams: [UUID: AsyncStream<RoomEvent>.Continuation] = [:]
        private var lifecycleObservers: [NSObjectProtocol] = []

        /// For tests: frames go here instead of a socket.
        var testSink: ((Data) -> Void)?
        var backoff = Backoff()
        var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
        var helloTimeout: Double = 15
        /// How long a connection must stay up before the reconnect backoff starts again from the first step.
        var stablePeriod: Double = 10
        /// Calls to connect() that have not returned (tests check none is left hanging).
        private(set) var connectsInFlight = 0

        init(transport: RoomTransport, updateHz: Double?, sendTimes: Bool = false) {
            self.transport = transport
            self.sendTimes = sendTimes
            self.interval = updateHz.map { 1 / $0 } ?? 0
            if sendTimes { roomClock.want() }
        }

        // MARK: events

        /// Calls `handler` for every event until the subscription is cancelled.
        @discardableResult
        public func on(_ handler: @escaping @MainActor (RoomEvent) -> Void) -> Subscription {
            let id = UUID()
            handlers[id] = handler
            return Subscription { [weak self] in self?.handlers[id] = nil }
        }

        /// Called when anything changed.
        @discardableResult
        public func onState(_ fn: @escaping @MainActor () -> Void) -> Subscription { on { if case .state = $0 { fn() } } }
        /// Called when a player joins.
        @discardableResult
        public func onJoin(_ fn: @escaping @MainActor (Player) -> Void) -> Subscription { on { if case .join(let p) = $0 { fn(p) } } }
        /// Called with the id of a player who left.
        @discardableResult
        public func onLeave(_ fn: @escaping @MainActor (String) -> Void) -> Subscription { on { if case .leave(let id) = $0 { fn(id) } } }
        /// Called with the id of the new host.
        @discardableResult
        public func onHost(_ fn: @escaping @MainActor (String) -> Void) -> Subscription { on { if case .host(let id) = $0 { fn(id) } } }
        /// Called for every event another player sends.
        @discardableResult
        public func onMessage(_ fn: @escaping @MainActor (Message) -> Void) -> Subscription { on { if case .message(let m) = $0 { fn(m) } } }
        /// Called for notices and errors.
        @discardableResult
        public func onError(_ fn: @escaping @MainActor (MultiplayerError) -> Void) -> Subscription { on { if case .error(let e) = $0 { fn(e) } } }

        /// A stream of every event from now on. Each call makes a new stream; it ends when the room closes.
        public func events() -> AsyncStream<RoomEvent> {
            let id = UUID()
            let (stream, continuation) = AsyncStream<RoomEvent>.makeStream(bufferingPolicy: .bufferingNewest(256))
            if connection == .closed {
                continuation.finish()
                return stream
            }
            streams[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.streams[id] = nil }
            }
            return stream
        }

        private func emit(_ event: RoomEvent) {
            if case .state = event { objectWillChange.send() }
            for h in Array(handlers.values) { h(event) }
            for c in streams.values { c.yield(event) }
        }

        // MARK: state and events

        /// Merges a patch into your own state (null removes a key). Only keys whose value changed are sent; with
        /// `updateHz` changes are combined and sent at most that often. Call it when your state changes, not every frame.
        /// A change too big for one message is split over several; a single value too big for any message, or a
        /// number that isn't one (NaN, infinity), is not sent and is reported as an `.error` event.
        public func setMine(_ patch: JSONObject) {
            mineSetAt = nowMs
            if var mine = byId[myId] {
                mine.state = StatePatch.merge(mine.state, patch)
                byId[myId] = mine
                objectWillChange.send()
            }
            let combined = StatePatch.diffAgainstSent(staged: staged, patch: patch, lastSent: lastSentMine, uncertainDeletions: uncertainDeletions)
            if combined.isEmpty, mineSetAt - stampedAt >= max(Self.restAfter, 1500 * interval) {
                staged = [:]
                sendRest()
            }
            if interval == 0 {
                if !combined.isEmpty { sendMine(combined) }
                return
            }
            if combined.isEmpty {
                staged = [:]
                flushTask?.cancel()
                flushTask = nil
                return
            }
            staged = combined
            if flushTask == nil {
                let ns = UInt64(interval * 1_000_000_000)
                flushTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: ns)
                    guard !Task.isCancelled else { return }
                    self?.flushMine()
                }
            }
        }

        /// Merges a patch into the state shared by the whole room (subject to the game's write rules).
        public func setShared(_ patch: JSONObject) {
            flushMine()
            shared = StatePatch.merge(shared, patch)
            objectWillChange.send()
            sendSet("shared", patch)
        }

        /// Another player's state for drawing this frame: its numbers move smoothly between updates instead of jumping.
        /// Call it every frame. For cars, join with `sendTimes: true` and pass `.init(now: true)`.
        public func smoothed(_ player: Player, _ options: SmoothOptions = SmoothOptions()) -> JSONObject {
            guard let state = byId[player.id]?.state else { return [:] }
            if options.now, aheads[player.id] != nil {
                wantClock()
                if let now = roomClock.at(nowMs), let drawn = aheads[player.id]?.read(state, now: now, options) { return drawn }
            }
            return tracks[player.id]?.read(state, now: nowMs, options) ?? state
        }

        /// The room's time: milliseconds since the room opened, the same on every device within a few hundredths of a
        /// second. For lap times and anything that happens everywhere at once. 0 until it is measured, a moment after the
        /// first use.
        public var time: Double {
            wantClock()
            return roomClock.at(nowMs) ?? 0
        }

        /// How long a message takes to the game server and back, in milliseconds: the middle one of the last few
        /// measurements. nil until it is measured, a moment after the first use. Others don't see it; to show everyone's,
        /// let each player share their own now and then: `room.setMine(["ping": .number(Double(room.ping ?? 0))])`.
        public var ping: Int? {
            let start = !roomClock.wanted
            roomClock.wantPing()
            if start { runClock() }
            return roomClock.ping
        }

        /// Everyone in the room starts at the same moment, this many milliseconds from now (10 minutes at most); show it
        /// with `untilStart`. One player calls it, normally the host. Players who join later see it too. nil takes the start
        /// away.
        public func startIn(ms: Double?) {
            guard let ms else {
                startAsked = nil
                setShared([RoomClock.startKey: nil])
                roomClock.sharedChanged([RoomClock.startKey: nil], now: nowMs)
                return
            }
            startAsked = (ms.isFinite ? min(RoomClock.longestStart, max(0, ms)) : 0, nowMs)
            wantClock()
            setStartWhenKnown()
        }

        /// Milliseconds until the start that `startIn` set: count down while it is above 0, race once it is not (it goes on
        /// below 0, so -5000 is five seconds into the race). nil when no start is set.
        public var untilStart: Double? { roomClock.untilStart(now: nowMs) }

        /// Sends a one-off event to everyone else, or to one player with `to`.
        public func send(_ type: String, data: JSONValue = .null, to: String? = nil) {
            flushMine()
            let number = to == "host" ? 0 : to.flatMap { id in numbers.first { $0.value == id }?.key }
            raw(what: "send(\"\(type)\")") {
                if let to, number == nil {
                    return try Wire.request(["t": "send", "to": .string(to), "type": .string(type), "data": data])
                }
                return try Wire.send(type, data, to: number)
            }
        }

        /// Leaves the room: disconnects, cancels any pending reconnect and ends the event streams.
        public func leave() {
            guard !closedByUser else { return }
            flushMine(send: false)
            outbox = []
            raw(what: "leave") { try Wire.request(["t": "leave"]) }
            close()
        }

        /// Counts of messages and bytes since join; see `TrafficWindow`.
        public func traffic() -> TrafficCounts {
            var c = counts
            c.at = Date()
            return c
        }

        /// Closes the connection without leaving for good (what the app does in the background). `resume()` joins
        /// the same room again. Called for you on iOS and visionOS unless `handlesAppLifecycle` was false.
        public func suspend() {
            guard !closedByUser, !suspended else { return }
            flushMine()
            suspended = true
            stopReconnecting()
            if restore == nil { restore = (me?.state ?? [:], shared) }
            endAttempt(MultiplayerError.closedByCaller, close: .goingAway)
            connection = .suspended
            emit(.state)
        }

        /// Joins the same room again after `suspend()`.
        public func resume() {
            guard suspended, !closedByUser else { return }
            suspended = false
            connection = .reconnecting
            emit(.state)
            startReconnect(after: 0)
        }

        // MARK: connection
        //
        // One connection attempt at a time. Each attempt (ticket request, socket, hello, welcome) has an id;
        // starting another attempt, suspend(), leave() and task cancellation end the current one, so answers,
        // socket callbacks and timeouts that belong to an ended attempt are ignored. The caller waiting on an
        // attempt is resumed exactly once. At most one reconnect task exists; a newer one replaces it.

        /// How long to wait before each retry of a join that answered WORLD_UNAVAILABLE (kept worlds, ADR 0044):
        /// three more tries after 1, 2 and 3 seconds, then the error is reported to the game. Same as the JS SDK.
        static let worldUnavailableDelays: [Double] = [1, 2, 3]

        /// The first join of a room (Client.join, and tests with a mock transport). A kept world that can't open
        /// this moment answers WORLD_UNAVAILABLE: nothing was opened, the stored world is safe and the room opens
        /// again shortly, so the whole join is retried after 1, 2 and 3 seconds before the error is reported.
        static func join(transport: RoomTransport, room: String?, updateHz: Double?, sendTimes: Bool = false,
                         worldRetryDelays: [Double] = Room.worldUnavailableDelays) async throws -> Room {
            var attempt = 0
            while true {
                let r = Room(transport: transport, updateHz: updateHz, sendTimes: sendTimes)
                do {
                    try await r.connect(room)
                    try Task.checkCancellation()
                    return r
                } catch {
                    r.discard()
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    let e = MultiplayerError.network(error)
                    if e.code == "WORLD_UNAVAILABLE", attempt < worldRetryDelays.count {
                        let delay = worldRetryDelays[attempt]
                        attempt += 1
                        if delay > 0 {
                            do {
                                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                            } catch {
                                throw CancellationError()
                            }
                        }
                        try Task.checkCancellation()
                        continue
                    }
                    throw e
                }
            }
        }

        func connect(_ requested: String?) async throws {
            connectsInFlight += 1
            defer { connectsInFlight -= 1 }
            try Task.checkCancellation()
            guard !closedByUser, !suspended else { throw MultiplayerError.closedByCaller }
            endAttempt(MultiplayerError.closedByCaller)
            let id = attemptId
            flushMine(send: false)
            let ticket = moving
                ? try await transport.requestTicket(movingTo: code)
                : try await transport.requestTicket(room: requested ?? (code.isEmpty ? nil : code))
            // The answer may come after suspend(), leave(), cancellation or a newer attempt: then it is not used.
            try Task.checkCancellation()
            guard id == attemptId, !closedByUser, !suspended else { throw MultiplayerError.closedByCaller }
            if let r = ticket.region { region = r }
            // Only the first join says so: later ones name the room.
            if let s = ticket.widenAfterSeconds { widenAfter = Double(s) }
            let s = transport.openSocket(ticket.wsUrl)
            socket = s
            numbers = [:]
            let hello = try Wire.request(["t": "hello", "v": .number(Double(Ludport.protocolVersion)), "token": .string(ticket.token)])
            let timeout = helloTimeout
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    let timer = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        self?.attemptFailed(id, MultiplayerError(code: "HELLO_TIMEOUT", message: "No answer from the room server within \(Int(timeout)) seconds.", fix: "Retry shortly."))
                    }
                    pending = Pending(id: id, continuation: cont, timer: timer)
                    s.send(hello) { [weak self] error in
                        if let error { self?.attemptFailed(id, MultiplayerError.network(error)) }
                    }
                    Task { @MainActor [weak self] in await self?.receiveLoop(s, id) }
                    if Task.isCancelled { attemptFailed(id, CancellationError()) }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.attemptFailed(id, CancellationError()) }
            }
        }

        /// Ends the current attempt: closes its socket, drops queued frames and resumes a caller waiting for its
        /// welcome with `error`. Everything that still carries the old attempt id is ignored from now on.
        private func endAttempt(_ error: Error, close code: URLSessionWebSocketTask.CloseCode = .goingAway) {
            attemptId += 1
            connected = false
            stopWidening()
            roomClock.lost()
            clockTask?.cancel()
            clockTask = nil
            restTask?.cancel()
            stableTask?.cancel()
            stableTask = nil
            drainTask?.cancel()
            drainTask = nil
            mapTask?.cancel()
            mapTask = nil
            outbox = []
            socket?.cancel(code)
            socket = nil
            if let p = pending {
                pending = nil
                p.timer.cancel()
                p.continuation.resume(throwing: error)
            }
        }

        /// The attempt `id` failed (no welcome, a send failed, the socket closed). Before the welcome the waiting
        /// connect() throws and its caller decides; after it, the room reconnects. Repeated reports count once.
        private func attemptFailed(_ id: Int, _ error: Error) {
            guard id == attemptId else { return }
            if pending != nil {
                endAttempt(error)
                return
            }
            guard socket != nil || connected else { return }
            if connected { lastSentMine = StatePatch.uncertain(lastSentMine, mine: byId[myId]?.state) }
            endAttempt(error)
            scheduleReconnect()
        }

        private func receiveLoop(_ s: RoomSocket, _ id: Int) async {
            while true {
                let message: Data
                do {
                    message = try await s.receive()
                } catch {
                    attemptFailed(id, MultiplayerError(code: "NODE_UNAVAILABLE", message: "Connection closed before joining (\(error.localizedDescription)).", fix: "Retry shortly."))
                    return
                }
                guard id == attemptId else { return }
                receive(message)
            }
        }

        private func close() {
            closedByUser = true
            stopReconnecting()
            flushTask?.cancel()
            flushTask = nil
            endAttempt(MultiplayerError.closedByCaller, close: .normalClosure)
            for o in lifecycleObservers { NotificationCenter.default.removeObserver(o) }
            lifecycleObservers = []
            connection = .closed
            emit(.closed)
            for c in streams.values { c.finish() }
            streams = [:]
        }

        /// A room whose first join failed: no events, nothing left running.
        func discard() {
            closedByUser = true
            stopReconnecting()
            flushTask?.cancel()
            flushTask = nil
            endAttempt(MultiplayerError.closedByCaller)
            connection = .closed
        }

        private func stopReconnecting() {
            reconnectToken += 1
            reconnectTask?.cancel()
            reconnectTask = nil
        }

        private func scheduleReconnect() {
            guard !closedByUser, !suspended else { return }
            attempts += 1
            counts.reconnects += 1
            if restore == nil { restore = (me?.state ?? [:], shared) }
            let delay = reconnectNow ? 0 : backoff.delay(attempt: attempts)
            reconnectNow = false
            connection = .reconnecting
            emit(.reconnecting(attempt: attempts))
            emit(.state)
            startReconnect(after: delay)
        }

        /// Starts the one reconnect task, replacing any earlier one.
        private func startReconnect(after delay: Double, moving: Bool = false) {
            stopReconnecting()
            let token = reconnectToken
            reconnectTask = Task { @MainActor [weak self] in
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                guard let self, !Task.isCancelled, token == self.reconnectToken else { return }
                await self.attemptReconnect(token, moving: moving)
            }
        }

        /// `moving`: the first try to reach a room farther away, which is no reconnect to the game.
        private func attemptReconnect(_ token: Int, moving: Bool) async {
            guard !closedByUser, !suspended else { return }
            do {
                try await connect(nil)
                guard token == reconnectToken else { return }
                reconnectTask = nil
                if !moving { emit(.reconnected(missed)) }
            } catch {
                // Ended by suspend(), leave() or a newer attempt: whoever ended it is in charge now.
                guard token == reconnectToken, !closedByUser, !suspended else { return }
                reconnectTask = nil
                let e = MultiplayerError.network(error)
                if !e.isRetryable {
                    emit(.error(e))
                    close()
                } else {
                    scheduleReconnect()
                }
            }
        }

        #if canImport(UIKit) && (os(iOS) || os(visionOS) || os(tvOS))
        func observeAppLifecycle() {
            let nc = NotificationCenter.default
            lifecycleObservers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.suspend() }
            })
            lifecycleObservers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.resume() }
            })
        }
        #else
        /// macOS apps keep running when hidden or in the background, so the connection stays open.
        func observeAppLifecycle() {}
        #endif

        // MARK: a player who is alone

        /// When asking for a room farther away got no answer, how many seconds until the next try.
        static let widerRetrySeconds: Double = 30

        private func stopWidening() {
            aloneToken += 1
            aloneTask?.cancel()
            aloneTask = nil
        }

        /// Starts or stops the wait for company, after every change to who is in the room.
        private func watchAlone(after seconds: Double? = nil) {
            guard widenAfter > 0, connected, byId.count == 1 else { return stopWidening() }
            guard aloneTask == nil else { return }
            let token = aloneToken
            let delay = seconds ?? widenAfter
            aloneTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let transport = self?.transport, let code = self?.code else { return }
                let answer = await transport.findWider(than: code)
                // Somebody came meanwhile, or this connection is over.
                guard let self, token == self.aloneToken else { return }
                self.aloneTask = nil
                if let room = answer?.room {
                    self.move(to: room)
                } else if answer == nil || answer?.askAgainSeconds != nil {
                    self.watchAlone(after: answer?.askAgainSeconds.map(Double.init) ?? Self.widerRetrySeconds)
                }
            }
        }

        /// Leaves this room, where nobody else is, for one with somebody in it.
        private func move(to room: String) {
            flushMine()
            outbox = []
            raw(what: "leave") { try Wire.request(["t": "leave"]) }
            endAttempt(MultiplayerError.closedByCaller, close: .normalClosure)
            code = room
            moving = true
            roomClock.forget()
            connection = .connecting
            emit(.state)
            startReconnect(after: 0, moving: true)
        }

        // MARK: sending
        //
        // Every frame is checked against limits.maxFrameBytes before it goes out, so the server never has to close
        // the connection with FRAME_TOO_LARGE. State patches are split into as many frames as needed. Frames that
        // restore state after a reconnect are paced to the server's message and byte rates; anything sent while
        // they wait queues behind them, so the server sees changes in the order they were made.

        private var frameLimit: Int { (limits?.maxFrameBytes).flatMap { $0 > 0 ? $0 : nil } ?? 16_384 }
        private var canSend: Bool { testSink != nil || (connected && socket != nil) }

        private func flushMine(send: Bool = true) {
            flushTask?.cancel()
            flushTask = nil
            let patch = staged
            staged = [:]
            if send, !patch.isEmpty { sendMine(patch) }
        }

        private func sendMine(_ patch: JSONObject, paced: Bool = false) {
            let unchanged = !uncertainDeletions && StatePatch.sameAsSent(patch, lastSentMine)
            let time = sendTimes && roomClock.ready ? roomClock.at(mineSetAt) : nil
            var stamped = patch
            if let time { stamped[Ahead.timeKey] = .number(time.rounded()) }
            var sent = sendSet("me", stamped, paced: paced)
            sent[Ahead.timeKey] = nil
            guard !sent.isEmpty else { return }
            if time != nil {
                stampedAt = mineSetAt
                atRest = false
                // For a game that calls setMine() only when something changed.
                rest(after: max(2 * Self.restAfter, 2500 * interval))
            }
            if unchanged { counts.unchangedMine += 1 }
            lastSentMine = StatePatch.mergeSent(lastSentMine, sent)
        }

        private func rest(after ms: Double) {
            restTask?.cancel()
            restTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(ms * 1_000_000))
                while !Task.isCancelled, let self, !self.atRest, self.canSend {
                    self.sendRest()
                    try? await Task.sleep(nanoseconds: 500_000_000) // right after a reconnect the time isn't measured yet
                }
            }
        }

        /// Your values didn't change for a moment: says so once, or the others would carry your last movement on.
        private func sendRest() {
            guard !atRest, staged.isEmpty, roomClock.ready, let time = roomClock.at(nowMs) else { return }
            atRest = true
            sendSet("me", [Ahead.timeKey: .number(time.rounded())])
        }

        // MARK: the room's time

        private var nowMs: Double { clock() * 1000 }

        private func wantClock() {
            guard !roomClock.wanted else { return }
            roomClock.want()
            runClock()
        }

        /// Keeps asking for the room's time while this connection lasts. Called again when the next time to ask changes.
        private func runClock() {
            clockTask?.cancel()
            clockTask = nil
            guard roomClock.wanted, canSend else { return }
            clockTask = Task { @MainActor [weak self] in
                while !Task.isCancelled, let wait = self?.askTime() {
                    try? await Task.sleep(nanoseconds: UInt64(max(1, wait) * 1_000_000))
                }
            }
        }

        /// Sends a ping if it is time to, and returns the ms until the next one. nil when this connection is gone.
        private func askTime() -> Double? {
            guard canSend else { return nil }
            if let n = roomClock.poll(now: nowMs), !pingClock(n) { roomClock.notSent(now: nowMs) }
            return roomClock.nextAt - nowMs
        }

        private func pingClock(_ n: Int) -> Bool {
            guard let ping = try? Wire.request(["t": "ping", "n": .number(Double(n))]),
                  budget.wait(bytes: ping.count, now: clock()) == 0 else { return false }
            budget.spend(bytes: ping.count, now: clock())
            if let testSink {
                testSink(ping)
                return true
            }
            let id = attemptId
            socket?.send(ping) { [weak self] error in
                if let error { self?.attemptFailed(id, MultiplayerError.network(error)) }
            }
            return true
        }

        private func setStartWhenKnown() {
            let now = nowMs
            guard let asked = startAsked, let time = roomClock.at(now) else { return }
            startAsked = nil
            let at = (time + asked.at + asked.wait - now).rounded()
            let start: JSONObject = [RoomClock.startKey: ["at": .number(at), "in": .number(asked.wait.rounded())]]
            setShared(start)
            roomClock.sharedChanged(start, now: now)
        }

        private func track(_ id: String, _ state: JSONObject, patch: JSONObject) {
            guard id != myId else { return }
            let now = nowMs
            if let t = patch[Ahead.timeKey]?.doubleValue {
                wantClock() // somebody sends times, so this game needs the clock
                aheads[id, default: Ahead()].push(state, t: t, now: roomClock.at(now) ?? t)
            }
            tracks[id, default: Track()].push(state, now: now)
        }

        /// Sends a `set` patch in as few frames as fit the frame limit. Returns the part that was sent.
        @discardableResult
        private func sendSet(_ scope: String, _ patch: JSONObject, paced: Bool = false) -> JSONObject {
            guard canSend, !patch.isEmpty else { return [:] }
            let limit = frameLimit
            let base = 4 // the kind of message and how many keys
            var chunks: [JSONObject] = []
            var current: JSONObject = [:]
            var size = base
            var notFinite: [String] = []
            var tooBig: [String] = []
            for key in patch.keys.sorted() {
                let value = patch[key]!
                var entry = Wire.Writer()
                do {
                    try entry.pair(key, value)
                } catch Wire.Refused.notFinite {
                    notFinite.append(key)
                    continue
                } catch {
                    tooBig.append(key)
                    continue
                }
                let cost = entry.bytes.count
                if base + cost > limit { tooBig.append(key); continue }
                if !current.isEmpty, size + cost > limit {
                    chunks.append(current)
                    current = [:]
                    size = base
                }
                size += cost
                current[key] = value
            }
            if !current.isEmpty { chunks.append(current) }
            let what = scope == "me" ? "setMine" : "setShared"
            if !notFinite.isEmpty { report(.notFinite, "\(what) key \(Self.list(notFinite))") }
            if !tooBig.isEmpty { report(.tooBig, "\(what) key \(Self.list(tooBig))") }
            var sent: JSONObject = [:]
            for chunk in chunks where raw(what: what, paced: paced, { try Wire.set(shared: scope == "shared", chunk) }) {
                sent.merge(chunk) { $1 }
            }
            return sent
        }

        /// Sends one frame, or queues it behind paced frames. False when not connected or the frame can't be sent.
        @discardableResult
        private func raw(what: String, paced: Bool = false, _ encode: () throws -> Data) -> Bool {
            guard canSend else { return false }
            let frame: Data
            do {
                frame = try encode()
            } catch {
                report(error as? Wire.Refused ?? .tooBig, what)
                return false
            }
            guard frame.count <= frameLimit else {
                report(.tooBig, what)
                return false
            }
            if paced || !outbox.isEmpty {
                outbox.append(frame)
                drain()
            } else {
                transmit(frame)
            }
            return true
        }

        private func transmit(_ frame: Data) {
            budget.spend(bytes: frame.count, now: clock())
            counts.sentMessages += 1
            counts.sentBytes += frame.count
            if let testSink {
                testSink(frame)
                return
            }
            guard let socket else { return }
            let id = attemptId
            socket.send(frame) { [weak self] error in
                if let error { self?.attemptFailed(id, MultiplayerError.network(error)) }
            }
        }

        /// Sends queued frames as fast as the server's rates allow.
        private func drain() {
            guard drainTask == nil else { return }
            while let head = outbox.first {
                let wait = budget.wait(bytes: head.count, now: clock())
                if wait > 0 {
                    let id = attemptId
                    drainTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                        guard let self, !Task.isCancelled, id == self.attemptId else { return }
                        self.drainTask = nil
                        self.drain()
                    }
                    return
                }
                outbox.removeFirst()
                transmit(head)
            }
        }

        /// Sends the map's messages soon, so what the game changes at one moment goes out together.
        private func sendMap(after seconds: Double = 0) {
            guard mapTask == nil, canSend else { return }
            mapTask = Task { @MainActor [weak self] in
                if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
                guard !Task.isCancelled else { return }
                self?.mapTask = nil
                self?.sendMapNow()
            }
        }

        private func sendMapNow() {
            while canSend, let next = map?.next(now: clock(), limit: frameLimit) {
                // What the game sent before goes first.
                let wait = outbox.isEmpty ? max(next.wait, budget.wait(bytes: next.bytes, now: clock())) : 0.05
                if wait > 0 { return sendMap(after: wait) }
                guard let frame = map?.take(now: clock(), limit: frameLimit) else { return }
                transmit(frame)
            }
        }

        private func report(_ refusal: Wire.Refused, _ what: String) {
            switch refusal {
            case .notFinite:
                emit(.error(MultiplayerError(
                    code: "BAD_MESSAGE",
                    message: "\(what) was not sent: it holds NaN or infinity.",
                    fix: "Send only finite numbers; check for division by zero before calling setMine, setShared or send."
                )))
            case .tooBig:
                emit(.error(MultiplayerError(
                    code: "FRAME_TOO_LARGE",
                    message: "\(what) was not sent: on its own it is larger than one message may be (\(frameLimit) bytes).",
                    fix: "Keep each value well under limits.maxFrameBytes; send only what changed, and split big data over several keys."
                )))
            }
        }

        nonisolated static func list(_ keys: [String]) -> String {
            keys.map { "\"\($0)\"" }.joined(separator: ", ")
        }

        // MARK: receiving

        func receive(_ frame: Data) {
            let incoming = try? Wire.read(frame, ids: &numbers)
            if let msg = incoming?.fields, msg["t"] == "pong" {
                roomClock.pong(msg["n"]?.intValue, roomTime: msg["time"]?.doubleValue, now: nowMs)
                runClock()
                setStartWhenKnown()
                return
            }
            counts.receivedMessages += 1
            counts.receivedBytes += frame.count
            guard let incoming, let t = incoming.fields["t"]?.stringValue else { return }
            let msg = incoming.fields
            switch t {
            case "welcome":
                let moved = moving
                moving = false
                // The own state goes along to the new room, as it is now. What was shared in the old one doesn't.
                if moved { restore = (me?.state ?? [:], [:]) }
                let gap = msg["missed"]?.objectValue
                missed = Reconnected(
                    seatKept: gap != nil, awayMs: gap?["ms"]?.intValue ?? 0, missedEvents: gap?["events"]?.intValue ?? 0
                )
                let again = !myId.isEmpty
                myId = msg["you"]?.stringValue ?? ""
                code = msg["room"]?.stringValue ?? code
                // Known from the start, so it is news only after a reconnect.
                let newHost = setHost(msg["host"]?.stringValue ?? "") && again
                shared = msg["shared"]?.objectValue ?? [:]
                if let l = msg["limits"]?.objectValue {
                    limits = Limits(
                        maxPlayers: l["maxPlayers"]?.intValue ?? 0,
                        maxFrameBytes: l["maxFrameBytes"]?.intValue ?? 0,
                        maxMessagesPerSecond: l["maxMessagesPerSecond"]?.intValue ?? 0,
                        maxBytesPerSecond: l["maxBytesPerSecond"]?.intValue,
                        maxStateBytes: l["maxStateBytes"]?.intValue
                    )
                }
                // The server lists players in the room's join order (like the JS SDK, keep it); joins are appended.
                byId = [:]
                order = incoming.players.map(\.id)
                for (id, p) in incoming.players {
                    byId[id] = Player(id: id, name: p["name"]?.stringValue ?? id, state: p["state"]?.objectValue ?? [:])
                }
                lastSentMine = StatePatch.sent(from: byId[myId]?.state ?? [:])
                uncertainDeletions = false
                connected = true
                connection = .connected
                budget = SendBudget(limits: limits, frameLimit: frameLimit, now: clock())
                tracks = [:]
                aheads = [:]
                roomClock.welcome(shared, now: nowMs)
                runClock()
                if let settings = msg["map"]?.objectValue {
                    let map = map ?? RoomMap(isHost: { [weak self] in self?.isHost ?? false }, changed: { [weak self] in self?.sendMap() })
                    self.map = map
                    map.connected(settings, fresh: moved)
                } else {
                    map = nil
                }
                for p in byId.values { track(p.id, p.state, patch: p.state) }
                if !atRest { rest(after: 500) }
                // The backoff starts again from its first step only once this connection has stayed up a while,
                // so a room that drops every connection right after the welcome doesn't cause a reconnect storm.
                let id = attemptId
                let stable = stablePeriod
                stableTask?.cancel()
                stableTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(stable * 1_000_000_000))
                    guard let self, !Task.isCancelled, id == self.attemptId, self.connected else { return }
                    self.attempts = 0
                }
                restoreAfterMove()
                if let p = pending {
                    pending = nil
                    p.timer.cancel()
                    p.continuation.resume()
                }
                watchAlone()
                if moved { emit(.moved(code: code, region: region)) }
                if newHost { emit(.host(host)) }
                emit(.state)
            case "joined":
                guard let p = msg["player"]?.objectValue, let id = p["id"]?.stringValue else { return }
                let view = Player(id: id, name: p["name"]?.stringValue ?? id, state: [:])
                byId[id] = view
                if !order.contains(id) {
                    // With "at" this player was here before you, and only didn't fit in a very full room's welcome.
                    order.insert(id, at: min(max(msg["at"]?.intValue ?? order.count, 0), order.count))
                }
                watchAlone()
                let newHost = msg["host"]?.stringValue.map(setHost) ?? false
                emit(.join(view))
                if newHost { emit(.host(host)) }
                emit(.state)
            case "left":
                guard let id = msg["player"]?.stringValue else { return }
                byId[id] = nil
                tracks[id] = nil
                aheads[id] = nil
                order.removeAll { $0 == id }
                watchAlone()
                let newHost = msg["host"]?.stringValue.map(setHost) ?? false
                emit(.leave(id))
                if newHost { emit(.host(host)) }
                emit(.state)
            case "host":
                // Games that hold seats: a new host without anyone joining or leaving.
                if let h = msg["host"]?.stringValue, setHost(h) { emit(.host(h)) }
                emit(.state)
            case "away", "back":
                guard let id = msg["player"]?.stringValue, var p = byId[id] else { return }
                p.away = t == "away"
                byId[id] = p
                emit(p.away ? .away(p) : .back(p))
                emit(.state)
            case "state":
                for (id, patch) in incoming.players {
                    guard var p = byId[id] else { continue }
                    p.state = StatePatch.merge(p.state, patch)
                    byId[id] = p
                    track(id, p.state, patch: patch)
                }
                if let s = msg["shared"]?.objectValue {
                    shared = StatePatch.merge(shared, s)
                    roomClock.sharedChanged(s, now: nowMs)
                    if roomClock.wanted, clockTask == nil { runClock() }
                }
                emit(.state)
            case "map":
                if let change = incoming.map { map?.receive(change) }
            case "msg":
                emit(.message(Message(from: msg["from"]?.stringValue ?? "", type: msg["type"]?.stringValue ?? "", data: msg["data"] ?? .null)))
            case "error":
                let e = MultiplayerError(
                    code: msg["code"]?.stringValue ?? "UNKNOWN",
                    message: msg["message"]?.stringValue ?? "",
                    fix: msg["fix"]?.stringValue ?? ""
                )
                let fatal = msg["fatal"]?.boolValue ?? true
                if ["RATE_LIMITED", "DATA_RATE_LIMITED", "STATE_TOO_LARGE", "MESSAGE_TOO_LARGE", "FRAME_TOO_LARGE"].contains(e.code) {
                    // The server dropped or refused a frame: send every key again on its next change.
                    lastSentMine = StatePatch.uncertain(lastSentMine, mine: byId[myId]?.state)
                    uncertainDeletions = true
                }
                if fatal, pending != nil {
                    endAttempt(e)
                    return
                }
                if e.code == "SERVER_MAINTENANCE" { reconnectNow = true }
                emit(.error(e))
            default:
                return
            }
        }

        /// True when this is another host than before.
        private func setHost(_ id: String) -> Bool {
            defer { host = id }
            return id != host
        }

        /// After a reconnect: if the room had to be opened again (its server restarted, or the app was in the
        /// background), it comes back without this player's state. Send it again, and the shared state too if this
        /// player is now the host, split to the frame limit and paced to the server's rates. What is sent is the state
        /// from the moment the connection was lost (as in the JS SDK); changes made while disconnected are not sent.
        /// Nothing else is migrated.
        private func restoreAfterMove() {
            guard let r = restore else { return }
            restore = nil
            if var mine = byId[myId], mine.state.isEmpty, !r.mine.isEmpty {
                mine.state = r.mine
                byId[myId] = mine
                sendMine(r.mine, paced: true)
            }
            if isHost, shared.isEmpty, !r.shared.isEmpty {
                shared = r.shared
                sendSet("shared", r.shared, paced: true)
            }
        }

        /// For tests and the device check app: drops the socket without a close frame, like a lost network.
        public func simulateNetworkDrop() {
            socket?.cancel(.abnormalClosure)
        }
    }
}
