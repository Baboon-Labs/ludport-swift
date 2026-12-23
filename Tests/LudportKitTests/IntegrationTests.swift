import Foundation
import Testing
@testable import LudportKit

/// Plays real rooms against a Ludport stack. Runs only when both variables are set:
///
///     LUDPORT_TEST_BASE_URL=http://localhost:8787 LUDPORT_TEST_PUBLIC_KEY=pk_... swift test
///
/// Use a game made for testing: every player here joins with `test: true` (left out of the game's metrics), and
/// the rooms are named SWIFT-IT-…
private let integrationBaseURL = ProcessInfo.processInfo.environment["LUDPORT_TEST_BASE_URL"].flatMap(URL.init(string:))
private let integrationPublicKey = ProcessInfo.processInfo.environment["LUDPORT_TEST_PUBLIC_KEY"]

@MainActor
@Suite(.enabled(if: integrationBaseURL != nil && integrationPublicKey != nil), .serialized)
struct IntegrationTests {
    static let baseURL = integrationBaseURL
    static let publicKey = integrationPublicKey

    func client(_ name: String, store: Ludport.PlayerStore = Ludport.MemoryPlayerStore()) -> Ludport.Client {
        Ludport.Client(publicKey: Self.publicKey!, baseURL: Self.baseURL!, name: name, test: true, playerStore: store)
    }

    func roomCode() -> String { "SWIFT-IT-\(UUID().uuidString.prefix(6))".uppercased() }

    /// Waits until `condition` is true, checking every 25 ms.
    func waitUntil(_ what: String, timeout: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw Ludport.MultiplayerError(code: "TEST_TIMEOUT", message: "Timed out waiting for \(what)", fix: "") }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    @Test func twoPlayersPlayBothWays() async throws {
        let code = roomCode()
        let started = Date()
        let a = try await client("swift-a").join(room: code, handlesAppLifecycle: false)
        let joinMs = Int(Date().timeIntervalSince(started) * 1000)
        let b = try await client("swift-b").join(room: code, handlesAppLifecycle: false)
        defer { a.leave(); b.leave() }
        #expect(a.code == code && b.code == code)
        print("LUDPORT-IT first join \(joinMs) ms, region \(a.region?.id ?? "?")")
        try await waitUntil("A to see B") { a.others.map(\.id) == [b.myId] }
        #expect(a.isHost != b.isHost)

        var bGot: [Ludport.Message] = []
        b.onMessage { bGot.append($0) }
        a.setMine(["x": 10, "y": 20])
        a.send("wave", data: ["from": "a"])
        try await waitUntil("B to see A's state") { b.player(a.myId)?.state == ["x": 10, "y": 20] }
        try await waitUntil("B to get the wave") { bGot.contains { $0.type == "wave" && $0.from == a.myId } }

        var aGot: [Ludport.Message] = []
        a.onMessage { aGot.append($0) }
        b.send("direct", data: 1, to: a.myId)
        try await waitUntil("A to get the direct event") { aGot.contains { $0.type == "direct" && $0.data == 1 } }

        let host = a.isHost ? a : b
        let other = a.isHost ? b : a
        host.setShared(["round": 2])
        try await waitUntil("shared state") { other.shared["round"] == 2 }

        #expect(a.traffic().sentMessages >= 2)
        #expect(b.traffic().receivedMessages >= 3)

        // The first use starts the measuring.
        #expect(a.ping == nil)
        try await waitUntil("the ping", timeout: 2) { a.ping != nil }
        #expect((0...200).contains(a.ping ?? -1))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LUDPORT_TEST_MAP_PUBLIC_KEY"] != nil))
    func twoPlayersBuildOnOneMap() async throws {
        let key = ProcessInfo.processInfo.environment["LUDPORT_TEST_MAP_PUBLIC_KEY"]!
        func join(_ name: String, _ code: String) async throws -> Ludport.Room {
            let c = Ludport.Client(publicKey: key, baseURL: Self.baseURL!, name: name, test: true, playerStore: Ludport.MemoryPlayerStore())
            return try await c.join(room: code, handlesAppLifecycle: false)
        }
        let code = roomCode()
        let a = try await join("swift-a", code)
        let b = try await join("swift-b", code)
        defer { a.leave(); b.leave() }
        let mine = try #require(a.map)
        let theirs = try #require(b.map)
        mine.watch(x: 0, z: 0)
        try await waitUntil("25 areas") { mine.areas.count == 25 }
        func each(_ i: Int) -> (x: Int, y: Int, z: Int, value: UInt8) { (i % 50 - 25, i / 1000, i / 50 % 20 - 10, UInt8(i % 255 + 1)) }
        for i in 0..<3000 {
            let c = each(i)
            #expect(mine.set(x: c.x, y: c.y, z: c.z, to: c.value))
        }
        theirs.watch(x: 0, z: 0)
        try await waitUntil("B to see every cell") {
            (0..<3000).allSatisfy { let c = each($0); return theirs.get(x: c.x, y: c.y, z: c.z) == c.value }
        }
        var seen: [Ludport.MapCell] = []
        mine.onCell { seen.append($0) }
        theirs.set(x: -1, y: 63, z: -1, to: 200)
        try await waitUntil("A to see B's change") { seen == [Ludport.MapCell(x: -1, y: 63, z: -1, value: 200, from: b.myId)] }
        // A dropout: what B builds meanwhile is there afterwards, and so is what A builds.
        a.simulateNetworkDrop()
        try await waitUntil("the drop") { a.connection == .reconnecting }
        mine.set(x: 5, y: 40, z: 5, to: 9)
        theirs.set(x: 6, y: 40, z: 5, to: 10)
        try await waitUntil("the same map again") { mine.get(x: 6, y: 40, z: 5) == 10 && theirs.get(x: 5, y: 40, z: 5) == 9 }
        mine.watch(x: 2000, z: -2000)
        try await waitUntil("far away") { mine.has(x: 2000, z: -2000) && !mine.has(x: 0, z: 0) }
        mine.watch(x: 0, z: 0)
        try await waitUntil("home again") { mine.get(x: 6, y: 40, z: 5) == 10 }
        let plain = try await client("swift-c").join(handlesAppLifecycle: false)
        #expect(plain.map == nil)
        plain.leave()
    }

    @Test func savedPlayerKeepsItsId() async throws {
        let store = Ludport.MemoryPlayerStore()
        let code = roomCode()
        let first = try await client("swift-id", store: store).join(room: code, handlesAppLifecycle: false)
        let id = first.myId
        first.leave()
        #expect(store.load(publicKey: Self.publicKey!)?.id == id)
        let again = try await client("swift-id", store: store).join(room: code, handlesAppLifecycle: false)
        defer { again.leave() }
        #expect(again.myId == id)
    }

    @Test func rejectedPlayerIsKeptAndReported() async throws {
        let store = Ludport.MemoryPlayerStore()
        let wrong = Ludport.PlayerCredentials(id: "p_" + String(repeating: "0", count: 24), secret: String(repeating: "y", count: 43))
        store.save(wrong, publicKey: Self.publicKey!)
        let keep = client("swift-keep", store: store)
        keep.replacePlayer = false
        await #expect(throws: Ludport.MultiplayerError.self) { _ = try await keep.join(handlesAppLifecycle: false) }
        #expect(keep.player == wrong)
        #expect(keep.replacedPlayers.isEmpty)

        let c = client("swift-new", store: store)
        var seen: [String] = []
        c.onPlayerReplaced = { previous, current in seen.append("\(previous.id)->\(current.id)") }
        let room = try await c.join(handlesAppLifecycle: false)
        defer { room.leave() }
        #expect(room.myId != wrong.id)
        #expect(c.replacedPlayers == [wrong])
        #expect(store.load(publicKey: "\(Self.publicKey!).replaced") == wrong)
        #expect(seen == ["\(wrong.id)->\(room.myId)"])
    }

    @Test func reconnectsAfterNetworkDropAndRestoresState() async throws {
        let code = roomCode()
        let a = try await client("swift-a").join(room: code, handlesAppLifecycle: false)
        let b = try await client("swift-b").join(room: code, handlesAppLifecycle: false)
        defer { a.leave(); b.leave() }
        b.setMine(["hp": 7])
        try await waitUntil("A to see B's state") { a.player(b.myId)?.state["hp"] == 7 }
        var events: [String] = []
        b.on { e in
            if case .reconnecting(let n) = e { events.append("reconnecting \(n)") }
            if case .reconnected = e { events.append("reconnected") }
        }
        let id = b.myId
        let dropped = Date()
        b.simulateNetworkDrop()
        try await waitUntil("B to reconnect") { events.contains("reconnected") }
        print("LUDPORT-IT drop to reconnected \(Int(Date().timeIntervalSince(dropped) * 1000)) ms")
        #expect(events.first == "reconnecting 1")
        #expect(b.myId == id)
        #expect(b.connection == .connected)
        try await waitUntil("A to see B's state again") { a.player(b.myId)?.state["hp"] == 7 }
        #expect(b.traffic().reconnects == 1)
    }

    @Test func suspendAndResumeRejoinsTheSameRoom() async throws {
        let code = roomCode()
        let a = try await client("swift-a").join(room: code, handlesAppLifecycle: false)
        let b = try await client("swift-b").join(room: code, handlesAppLifecycle: false)
        defer { a.leave(); b.leave() }
        a.setMine(["x": 1])
        try await waitUntil("B to see A") { b.player(a.myId)?.state["x"] == 1 }
        let id = a.myId
        a.suspend()
        #expect(a.connection == .suspended)
        try await waitUntil("B to see A leave") { b.player(id) == nil }
        a.resume()
        try await waitUntil("A back in the room") { a.connection == .connected }
        #expect(a.myId == id && a.code == code)
        try await waitUntil("B to see A again with its state") { b.player(id)?.state["x"] == 1 }
    }

    /// State close to the room's limits comes back after a rejoin without the server closing the connection. In bytes
    /// it fits one frame; as JSON text the same state needed two.
    @Test func restoresStateNearTheFrameLimit() async throws {
        let code = roomCode()
        let a = try await client("swift-a").join(room: code, handlesAppLifecycle: false)
        let b = try await client("swift-b").join(room: code, handlesAppLifecycle: false)
        defer { a.leave(); b.leave() }
        var errors: [String] = []
        a.onError { errors.append($0.code) }
        // Together 16,359 bytes of state as the server counts it (the limit is 16,384), and 16,356 bytes as one frame.
        let big1 = String(repeating: "a", count: 8_170), big2 = String(repeating: "b", count: 8_170)
        a.setMine(["one": .string(big1)])
        a.setMine(["two": .string(big2)])
        try await waitUntil("B to see A's state") { b.player(a.myId)?.state.count == 2 }
        let id = a.myId
        a.suspend()
        try await waitUntil("B to see A leave") { b.player(id) == nil }
        let sentBefore = a.traffic().sentMessages, bytesBefore = a.traffic().sentBytes
        a.resume()
        try await waitUntil("B to see A's state again") {
            b.player(id)?.state["one"]?.stringValue == big1 && b.player(id)?.state["two"]?.stringValue == big2
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(a.connection == .connected)
        #expect(a.traffic().reconnects == 0)
        #expect(a.traffic().sentMessages - sentBefore == 1)
        #expect(a.traffic().sentBytes - bytesBefore == 16_356)
        #expect(errors.isEmpty, "\(errors)")
    }

    /// Needs a game with one seat and the setting waitingLine: LUDPORT_TEST_LINE_PUBLIC_KEY.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LUDPORT_TEST_LINE_PUBLIC_KEY"] != nil))
    func waitsInLineForAFullGame() async throws {
        let key = ProcessInfo.processInfo.environment["LUDPORT_TEST_LINE_PUBLIC_KEY"]!
        func player(_ name: String) -> Ludport.Client {
            Ludport.Client(publicKey: key, baseURL: Self.baseURL!, name: name, test: true, playerStore: Ludport.MemoryPlayerStore())
        }
        let first = try await player("swift-seated").join(handlesAppLifecycle: false)
        await #expect(throws: Ludport.MultiplayerError.self) { _ = try await player("swift-no-line").join(handlesAppLifecycle: false) }

        // The first in line changes their mind, the second says no, the third gets the seat.
        var places: [[Int]] = [[], [], []]
        var asked = 0
        let quitter = Task {
            try await player("swift-quits").join(handlesAppLifecycle: false, waitInLine: .init(onPlace: { places[0].append($0) }))
        }
        try await waitUntil("first place") { places[0] == [1] }
        let refused = Task {
            try await player("swift-says-no").join(handlesAppLifecycle: false, waitInLine: .init(
                onPlace: { places[1].append($0) },
                onTurn: { asked = $0; return false }
            ))
        }
        try await waitUntil("second place") { places[1] == [2] }
        let winner = Task {
            try await player("swift-wins").join(handlesAppLifecycle: false, waitInLine: .init(
                onPlace: { places[2].append($0) },
                onTurn: { _ in true }
            ))
        }
        try await waitUntil("third place") { places[2] == [3] }
        quitter.cancel()
        try await waitUntil("moving up") { places[1] == [2, 1] && places[2].last == 2 }
        await #expect(throws: CancellationError.self) { _ = try await quitter.value }
        first.leave()
        do {
            _ = try await refused.value
            Issue.record("joined after saying no")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "TURN_MISSED")
        }
        #expect(asked == 15)
        try await winner.value.leave()
    }

    /// Needs a game with the setting holdSeatSeconds: LUDPORT_TEST_HELD_PUBLIC_KEY.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LUDPORT_TEST_HELD_PUBLIC_KEY"] != nil))
    func keepsTheSeatOfADroppedPlayerButNotOfOneWhoLeaves() async throws {
        let key = ProcessInfo.processInfo.environment["LUDPORT_TEST_HELD_PUBLIC_KEY"]!
        let code = roomCode()
        func player(_ name: String) async throws -> Ludport.Room {
            try await Ludport.Client(publicKey: key, baseURL: Self.baseURL!, name: name, test: true, playerStore: Ludport.MemoryPlayerStore())
                .join(room: code, handlesAppLifecycle: false)
        }
        let a = try await player("swift-a"), b = try await player("swift-b"), dropper = try await player("swift-drops")
        defer { a.leave(); b.leave(); dropper.leave() }
        let watchers = [a, b]
        dropper.setMine(["hp": 7])
        let id = dropper.myId
        try await waitUntil("the others to see the state") { watchers.allSatisfy { $0.player(id)?.state["hp"] == 7 } }

        // What each of the others hears about who comes and goes.
        var heard: [[String]] = [[], []]
        for (i, w) in watchers.enumerated() {
            w.on { e in
                switch e {
                case .join(let p): heard[i].append("join \(p.id)")
                case .leave(let id): heard[i].append("leave \(id)")
                case .away(let p): heard[i].append("away \(p.id)")
                case .back(let p): heard[i].append("back \(p.id)")
                default: break
                }
            }
        }
        var reconnected: Ludport.Reconnected?
        dropper.on { if case .reconnected(let r) = $0 { reconnected = r } }
        dropper.simulateNetworkDrop()
        try await waitUntil("the dropped player to reconnect") { reconnected != nil }
        #expect(reconnected?.seatKept == true)
        #expect(dropper.myId == id && dropper.me?.state == ["hp": 7])
        try await Task.sleep(nanoseconds: 500_000_000)
        // Nothing at all when the player was back before the server noticed.
        for h in heard { #expect(h == ["away \(id)", "back \(id)"] || h.isEmpty, "\(h)") }
        #expect(watchers.allSatisfy { $0.player(id)?.state == ["hp": 7] && $0.player(id)?.away == false })

        // The goodbye reaches the server before the connection closes: no seat is held, not once in 20 times.
        var slowest = 0
        for round in 1...20 {
            let leaver = round == 1 ? dropper : try await player("swift-leaves")
            let gone = leaver.myId
            try await waitUntil("the others to see the player") { watchers.allSatisfy { $0.player(gone) != nil } }
            heard = [[], []]
            let started = Date()
            leaver.leave()
            try await waitUntil("the others to hear about leave \(round)") { heard.allSatisfy { !$0.isEmpty } }
            slowest = max(slowest, Int(Date().timeIntervalSince(started) * 1000))
            #expect(heard == [["leave \(gone)"], ["leave \(gone)"]], "leave \(round)")
        }
        print("LUDPORT-IT slowest of 20 leaves \(slowest) ms")
        #expect(slowest < 2_000) // the seat would be held for 5 seconds
    }

    /// Players with different `format` numbers never share a room.
    @Test func otherFormatsNeverShareARoom() async throws {
        let code = roomCode()
        func player(_ name: String, _ format: Int) -> Ludport.Client {
            let c = client(name)
            c.format = format
            return c
        }
        let old = try await player("swift-v1", 1).join(room: code, handlesAppLifecycle: false)
        do {
            _ = try await player("swift-v2", 2).join(room: code, handlesAppLifecycle: false)
            Issue.record("joined a room of another format")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "FORMAT_MISMATCH")
        }
        let same = try await player("swift-v1b", 1).join(room: code, handlesAppLifecycle: false)
        try await waitUntil("the same number to meet") { old.others.count == 1 }
        same.leave()
        old.leave()
    }

    /// Needs tests/native-devices/mixed-room/run.ts: every library in one room reads the same values from every other.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LUDPORT_TEST_MIXED_ROOM"] != nil))
    func readsEveryOtherLibrary() async throws {
        let env = ProcessInfo.processInfo.environment
        let others = env["LUDPORT_TEST_MIXED_PLAYERS"]!.split(separator: ",").map(String.init).filter { $0 != "swift" }
        let raw = JSONValue.bytes(Data([0, 1, 254, 255]))
        let values: [String: JSONValue] = [
            "n": 120.1, "text": "Zoë 🎮", "big": 1_234_567_890, "list": [-7, nil, ["a": true]], "raw": raw,
        ]
        let r = try await client("swift").join(room: env["LUDPORT_TEST_MIXED_ROOM"]!, handlesAppLifecycle: false)
        defer { r.leave() }
        var events: Set<String> = []
        r.onMessage { m in
            if m.data == raw, let who = r.player(m.from)?.state["who"]?.stringValue { events.insert(who) }
        }
        r.setMine(values.merging(["who": "swift"]) { a, _ in a })
        func state(_ who: String) -> [String: JSONValue]? {
            r.others.first { $0.state["who"]?.stringValue == who }?.state
        }
        var sent = Date.distantPast
        try await waitUntil("every library's values", timeout: 60) {
            if Date().timeIntervalSince(sent) > 0.5 {
                r.send("here", data: raw)
                sent = Date()
            }
            return others.allSatisfy { who in
                state(who)?.filter { $0.key != "who" && $0.key != "done" } == values && events.contains(who)
            }
        }
        r.setMine(["done": true])
        try await waitUntil("everyone to be done", timeout: 60) { others.allSatisfy { state($0)?["done"]?.boolValue == true } }
        try await Task.sleep(nanoseconds: 1_500_000_000) // the others still have to hear "done"
    }

    @Test func unknownGameFailsWithPlayerMessage() async throws {
        let c = Ludport.Client(publicKey: "pk_doesNotExist000000", baseURL: Self.baseURL!, test: true, playerStore: Ludport.MemoryPlayerStore())
        do {
            _ = try await c.join(handlesAppLifecycle: false)
            Issue.record("joined an unknown game")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "GAME_NOT_FOUND")
            #expect(e.playerMessage == "This game isn't available right now.")
            #expect(!e.isRetryable)
        }
    }
}
