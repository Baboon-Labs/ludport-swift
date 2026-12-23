import Foundation
import Testing
@testable import LudportKit

/// Connection handling against a mock transport: reconnects, suspension, cancellation, restore and send failures.
/// Each test drives the exact order of events, so none depends on a server or on timing luck.
@MainActor @Suite struct ConnectionTests {
    /// A transport whose sockets answer the hello with a welcome (`welcome` decides which).
    func transport(_ welcome: @escaping @MainActor (Int) -> String? = { _ in Frames.welcome() }) -> MockTransport {
        let t = MockTransport()
        t.onOpen = { [unowned t] s in
            let n = t.sockets.count
            s.onSend = { [unowned s] message in
                if message["t"] == "hello", let w = welcome(n) { s.deliver(w) }
            }
        }
        return t
    }

    func fastRetries(_ room: Ludport.Room) {
        room.backoff = Backoff(base: 0.001, cap: 0.001)
    }

    func join(_ t: MockTransport, updateHz: Double? = nil) async throws -> Ludport.Room {
        let room = try await Ludport.Room.join(transport: t, room: "R", updateHz: updateHz)
        fastRetries(room)
        return room
    }

    func events(_ room: Ludport.Room) -> () -> [String] {
        var seen: [String] = []
        room.on { e in
            switch e {
            case .reconnecting(let n): seen.append("reconnecting \(n)")
            case .reconnected: seen.append("reconnected")
            case .closed: seen.append("closed")
            case .error(let e): seen.append("error \(e.code)")
            default: break
            }
        }
        return { seen }
    }

    // MARK: finding 1: one connection attempt at a time

    @Test func suspendWhileWaitingForWelcome() async throws {
        let answer = Flag(true)
        let t = transport { _ in answer.on ? Frames.welcome() : nil }
        let room = try await join(t)
        answer.on = false
        t.sockets[0].end()
        await eventually("reconnect socket opened") { t.sockets.count == 2 && t.sockets[1].helloSent }
        #expect(room.connectsInFlight == 1)

        room.suspend()
        await eventually("pending join resolved by suspend") { room.connectsInFlight == 0 }
        #expect(room.connection == .suspended)
        #expect(t.openSockets.isEmpty)

        answer.on = true
        room.resume()
        await eventually("connected again") { room.connection == .connected }
        #expect(t.openSockets.count == 1)
        #expect(room.connectsInFlight == 0)
    }

    @Test func suspendDuringTicketRequest() async throws {
        let t = transport()
        let room = try await join(t)
        t.autoTicket = false
        t.sockets[0].end()
        await eventually("reconnect asks for a ticket") { t.pendingTickets == 1 }
        room.suspend()
        room.resume()
        await eventually("second ticket request") { t.pendingTickets == 2 }
        // The answer to the request made before suspend() arrives late: it must not open a socket.
        t.answerTicket()
        await settle()
        #expect(t.sockets.count == 1)
        t.answerTicket()
        await eventually("connected again") { room.connection == .connected }
        #expect(t.sockets.count == 2)
        #expect(t.openSockets.count == 1)
        #expect(room.connectsInFlight == 0)
    }

    @Test func rapidBackgroundAndForeground() async throws {
        let t = transport()
        let room = try await join(t)
        for _ in 0..<6 {
            room.suspend()
            room.resume()
        }
        await eventually("connected again") { room.connection == .connected && room.connectsInFlight == 0 }
        await settle()
        #expect(t.openSockets.count == 1)
        #expect(room.connection == .connected)
        #expect(room.connectsInFlight == 0)
    }

    @Test func lateAnswersFromAnOldAttemptAreIgnored() async throws {
        let answer = Flag(true)
        let t = transport { _ in answer.on ? Frames.welcome() : nil }
        let room = try await join(t)
        room.helloTimeout = 0.2
        answer.on = false
        t.sockets[0].end()
        await eventually("reconnect socket opened") { t.sockets.count == 2 }
        let old = t.sockets[1]
        room.suspend()
        answer.on = true
        room.resume()
        await eventually("connected again") { room.connection == .connected }
        // The old attempt's socket now answers, fails and times out: nothing may change.
        old.deliver(Frames.welcome(you: "p_stale"))
        old.end()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(room.myId == "p_me")
        #expect(room.connection == .connected)
        #expect(t.openSockets.count == 1)
        #expect(t.sockets.count == 3)
    }

    @Test func failedHelloThenSuccessfulReconnect() async throws {
        let t = transport()
        let room = try await join(t)
        let seen = events(room)
        var failNext = true
        t.onOpen = { [unowned t] s in
            if failNext {
                failNext = false
                s.sendError = URLError(.networkConnectionLost)
                return
            }
            s.onSend = { [unowned s] message in if message["t"] == "hello" { s.deliver(Frames.welcome()) } }
            _ = t
        }
        t.sockets[0].end()
        await eventually("connected again") { room.connection == .connected && t.sockets.count == 3 }
        await settle()
        #expect(seen() == ["reconnecting 1", "reconnecting 2", "reconnected"])
        #expect(t.openSockets.count == 1)
    }

    // MARK: finding 4: cancelling a join

    @Test func cancelDuringTicketRequest() async throws {
        let t = transport()
        t.autoTicket = false
        let join = Task { try await Ludport.Room.join(transport: t, room: "R", updateHz: nil) }
        await eventually("ticket requested") { t.pendingTickets == 1 }
        join.cancel()
        t.answerTicket()
        let result = await join.result
        #expect(throws: CancellationError.self) { try result.get() }
        await settle()
        #expect(t.sockets.isEmpty)
    }

    @Test func cancelDuringHandshake() async throws {
        let t = transport { _ in nil }
        let join = Task { try await Ludport.Room.join(transport: t, room: "R", updateHz: nil) }
        await eventually("hello sent") { t.sockets.first?.helloSent == true }
        join.cancel()
        let result = await join.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(t.openSockets.isEmpty)
        // A welcome arriving now changes nothing and starts nothing.
        t.sockets[0].deliver(Frames.welcome())
        await settle()
        #expect(t.sockets.count == 1)
        #expect(t.requestedRooms.count == 1)
    }

    // MARK: finding 2: restore within the frame limit, no reconnect storm

    @Test func restoreSplitsStateThatFillsAFrame() async throws {
        let t = transport()
        let room = try await join(t)
        // Two values that are each fine on their own; together they don't fit one frame.
        let a = String(repeating: "a", count: 8_200), b = String(repeating: "b", count: 8_200)
        room.setMine(["a": .string(a)])
        room.setMine(["b": .string(b)])
        let first = t.sockets[0]
        #expect(first.sent.dropFirst().allSatisfy { $0.count <= 16_384 })
        first.end()
        await eventually("connected again") { room.connection == .connected && t.sockets.count == 2 }
        await eventually("state restored") { t.sockets[1].sent.count >= 3 }
        let frames = t.sockets[1].sent.dropFirst()
        #expect(frames.allSatisfy { $0.count <= 16_384 }, "frame sizes \(frames.map { $0.count })")
        var restored: JSONObject = [:]
        for f in t.sockets[1].sentJSON.dropFirst() { restored.merge(f["patch"]?.objectValue ?? [:]) { $1 } }
        #expect(restored == ["a": .string(a), "b": .string(b)])
        #expect(room.me?.state == ["a": .string(a), "b": .string(b)])
    }

    @Test func oversizedValueIsReportedNotSent() async throws {
        let t = transport()
        let room = try await join(t)
        let seen = events(room)
        room.setMine(["big": .string(String(repeating: "x", count: 17_000)), "small": 1])
        room.send("huge", data: .string(String(repeating: "y", count: 17_000)))
        await settle()
        let frames = t.sockets[0].sentJSON.dropFirst()
        #expect(frames.map { $0["patch"] } == [["small": 1]])
        #expect(seen() == ["error FRAME_TOO_LARGE", "error FRAME_TOO_LARGE"])
        #expect(room.connection == .connected)
    }

    @Test func backoffGrowsWhenEveryConnectionDropsAtOnce() async throws {
        let t = transport()
        let room = try await join(t)
        room.stablePeriod = 5
        let seen = events(room)
        for n in 1...3 {
            t.sockets[n - 1].end()
            await eventually("reconnect \(n)") { t.sockets.count == n + 1 && room.connection == .connected }
        }
        #expect(seen().filter { $0.hasPrefix("reconnecting") } == ["reconnecting 1", "reconnecting 2", "reconnecting 3"])
    }

    @Test func backoffResetsOnceTheConnectionHasStayedUp() async throws {
        let t = transport()
        let room = try await join(t)
        room.stablePeriod = 0.05
        let seen = events(room)
        t.sockets[0].end()
        await eventually("reconnect 1") { t.sockets.count == 2 && room.connection == .connected }
        try await Task.sleep(nanoseconds: 150_000_000)
        t.sockets[1].end()
        await eventually("reconnect 2") { t.sockets.count == 3 && room.connection == .connected }
        #expect(seen().filter { $0.hasPrefix("reconnecting") } == ["reconnecting 1", "reconnecting 1"])
    }

    @Test func restoreRespectsTheByteRate() async throws {
        let limits: JSONObject = ["maxPlayers": 8, "maxFrameBytes": 1_000, "maxMessagesPerSecond": 30, "maxBytesPerSecond": 2_000]
        let t = transport { _ in Frames.welcome(limits: limits) }
        let room = try await join(t)
        for i in 0..<8 { room.setMine(["k\(i)": .string(String(repeating: "v", count: 900))]) }
        t.sockets[0].end()
        await eventually("connected again") { room.connection == .connected && t.sockets.count == 2 }
        await settle(0.02)
        let s = t.sockets[1]
        let early = s.sent.dropFirst().reduce(0) { $0 + $1.count }
        #expect(early <= 4_000, "sent \(early) bytes at once; the client allows 2 s of 2,000 B/s")
        // Something the game sends now goes after the restore, not in the middle of it.
        room.send("after")
        await eventually("restore finished", timeout: 5) { s.sentJSON.last?["type"] == "after" }
        let sets = s.sentJSON.dropFirst().filter { $0["t"] == "set" }
        #expect(sets.reduce(0) { $0 + ($1["patch"]?.objectValue?.count ?? 0) } == 8)
    }

    // MARK: finding 5: failed sends and numbers that aren't one

    @Test func numberThatIsNotFiniteIsReported() async throws {
        let t = transport()
        let room = try await join(t)
        let seen = events(room)
        room.setMine(["x": .number(.nan), "y": 1])
        room.send("bad", data: .number(.infinity))
        await settle()
        #expect(t.sockets[0].sentJSON.dropFirst().map { $0["patch"] } == [["y": 1]])
        #expect(seen() == ["error BAD_MESSAGE", "error BAD_MESSAGE"])
    }

    @Test func failedSendReconnectsOnceAndResendsState() async throws {
        let t = transport { _ in Frames.welcome(mine: ["x": 1]) }
        let room = try await join(t)
        let seen = events(room)
        t.sockets[0].sendError = URLError(.networkConnectionLost)
        room.setMine(["x": 2])
        room.setMine(["y": 3])
        room.send("hit")
        await eventually("connected again") { room.connection == .connected && t.sockets.count == 2 }
        await settle()
        #expect(seen().filter { $0.hasPrefix("reconnecting") } == ["reconnecting 1"])
        // The server still has x=1 (its welcome says so); a new x=2 must go out again.
        room.setMine(["x": 2])
        #expect(t.sockets.last?.sentJSON.last?["patch"] == ["x": 2])
    }

    // MARK: reconnect rules

    @Test func reconnectAsksForTheSameRoom() async throws {
        let t = transport { _ in Frames.welcome(room: "ROOM1") }
        let room = try await Ludport.Room.join(transport: t, room: nil, updateHz: nil)
        fastRetries(room)
        t.sockets[0].end()
        await eventually("connected again") { t.sockets.count == 2 && room.connection == .connected }
        #expect(t.requestedRooms == [nil, "ROOM1"])
    }

    @Test func serverMaintenanceRejoinsAtOnce() async throws {
        let t = transport()
        let room = try await join(t)
        room.backoff = Backoff(base: 60, cap: 60)
        let seen = events(room)
        t.sockets[0].deliver(Frames.error("SERVER_MAINTENANCE", fatal: true))
        t.sockets[0].end()
        await eventually("rejoined without waiting", timeout: 1) { seen().last == "reconnected" }
        #expect(t.sockets.count == 2)
        #expect(seen() == ["error SERVER_MAINTENANCE", "reconnecting 1", "reconnected"])
    }

    @Test func permanentErrorStopsReconnecting() async throws {
        let t = transport()
        let room = try await join(t)
        let seen = events(room)
        t.ticketErrors = [Ludport.MultiplayerError(code: "GAME_ARCHIVED", message: "m", fix: "f")]
        t.sockets[0].end()
        await eventually("closed") { room.connection == .closed }
        await settle()
        #expect(seen() == ["reconnecting 1", "error GAME_ARCHIVED", "closed"])
        #expect(t.requestedRooms.count == 2)
    }

    @Test func leaveDuringReconnectStopsEverything() async throws {
        let t = transport()
        let room = try await join(t)
        t.autoTicket = false
        t.sockets[0].end()
        await eventually("reconnect asks for a ticket") { t.pendingTickets == 1 }
        room.leave()
        t.answerTicket()
        await settle()
        #expect(t.sockets.count == 1)
        #expect(room.connection == .closed)
        #expect(room.connectsInFlight == 0)
        #expect(t.requestedRooms.count == 2)
    }

    @Test func leaveWhileWaitingToRetry() async throws {
        let t = transport()
        let room = try await join(t)
        room.backoff = Backoff(base: 0.1, cap: 0.1)
        t.sockets[0].end()
        await eventually("reconnecting") { room.connection == .reconnecting }
        room.leave()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(t.requestedRooms.count == 1)
        #expect(t.sockets.count == 1)
    }

    // MARK: finding 10: changes while disconnected

    /// Same as the JavaScript SDK: the state from the moment the connection was lost is sent again if the room came
    /// back without it; changes made while disconnected are not sent.
    @Test func changesWhileSuspendedAreNotSent() async throws {
        let roomKeptState = Flag(true)
        let t = transport { _ in roomKeptState.on ? Frames.welcome(mine: ["x": 1]) : Frames.welcome() }
        let room = try await join(t)
        room.setMine(["x": 1])
        room.suspend()
        room.setMine(["x": 2])
        #expect(t.sockets[0].sent.count == 1) // just the hello
        room.resume()
        await eventually("connected again") { room.connection == .connected && t.sockets.count == 2 }
        await settle()
        #expect(room.me?.state == ["x": 1])
        #expect(t.sockets[1].sent.count == 1)

        // Room reopened empty (its server restarted): the snapshot from the moment of suspension comes back.
        roomKeptState.on = false
        room.setMine(["x": 3])
        room.suspend()
        room.setMine(["x": 4])
        room.resume()
        await eventually("connected again") { room.connection == .connected && t.sockets.count == 3 }
        await settle()
        #expect(room.me?.state == ["x": 3])
        #expect(t.sockets[2].sentJSON.dropFirst().map { $0["patch"] } == [["x": 3]])
    }

    // MARK: kept worlds (ADR 0044)

    static func apiError(_ code: String, message: String = "m", fix: String = "f") -> Ludport.MultiplayerError {
        Ludport.MultiplayerError(code: code, message: message, fix: fix)
    }

    @Test func worldUnavailableIsRetriedThenJoins() async throws {
        let t = transport()
        t.ticketErrors = [Self.apiError("WORLD_UNAVAILABLE"), Self.apiError("WORLD_UNAVAILABLE"), Self.apiError("WORLD_UNAVAILABLE")]
        let room = try await Ludport.Room.join(transport: t, room: "CASTLE", updateHz: nil, worldRetryDelays: [0, 0, 0])
        #expect(t.requestedRooms.count == 4)
        #expect(t.requestedRooms.allSatisfy { $0 == "CASTLE" })
        #expect(room.code == "R")
        #expect(t.openSockets.count == 1)
        room.leave()
    }

    @Test func worldUnavailableGivesUpAfterThreeRetries() async throws {
        let t = transport()
        t.ticketErrors = [Self.apiError("WORLD_UNAVAILABLE"), Self.apiError("WORLD_UNAVAILABLE"), Self.apiError("WORLD_UNAVAILABLE"),
                          Self.apiError("WORLD_UNAVAILABLE", message: "This room keeps its world.", fix: "Try again in a few seconds.")]
        do {
            _ = try await Ludport.Room.join(transport: t, room: "CASTLE", updateHz: nil, worldRetryDelays: [0, 0, 0])
            Issue.record("join should throw")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "WORLD_UNAVAILABLE")
            #expect(e.message == "This room keeps its world.")
            #expect(e.fix == "Try again in a few seconds.")
            #expect(e.playerMessage == Ludport.MultiplayerError(code: "NODE_UNAVAILABLE", message: "", fix: "").playerMessage)
        }
        #expect(t.requestedRooms.count == 4)
        #expect(t.sockets.isEmpty)
    }

    @Test func worldLimitReachedIsNotRetriedAndHasAPlayerMessage() async throws {
        let t = transport()
        t.ticketErrors = [Self.apiError("WORLD_LIMIT_REACHED")]
        do {
            _ = try await Ludport.Room.join(transport: t, room: "NEWWORLD", updateHz: nil, worldRetryDelays: [0, 0, 0])
            Issue.record("join should throw")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "WORLD_LIMIT_REACHED")
            #expect(t.requestedRooms.count == 1)
            #expect(e.playerMessage.contains("saved rooms"))
            #expect(!e.isRetryable)
        }
    }

    @Test func ownershipLossErrorReconnectsAndRejoins() async throws {
        let t = transport()
        let room = try await join(t)
        let seen = events(room)
        let socket = t.sockets[0]
        socket.deliver(Frames.error("NODE_UNAVAILABLE", fatal: true))
        socket.end()
        await eventually("reconnected after NODE_UNAVAILABLE") { room.connection == .connected && t.sockets.count == 2 }
        await settle()
        #expect(seen().contains("error NODE_UNAVAILABLE"))
        #expect(seen().contains("reconnected"))
        #expect(t.requestedRooms.count == 2)
        #expect(t.openSockets.count == 1)
        room.leave()
    }
}
