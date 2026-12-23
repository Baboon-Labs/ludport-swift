import Foundation
import Testing
@testable import LudportKit

extension Ludport.Room {
    /// A message from the server, in JSON text (see WireText).
    func receive(_ json: String) { receive(WireText.server(json)) }
}

@Suite struct JSONValueTests {
    @Test func roundTripsThroughJSON() throws {
        let v: JSONValue = ["x": 10, "y": 2.5, "name": "Ada", "ok": true, "none": nil, "list": [1, "two", false], "o": ["a": 1]]
        let data = try JSONEncoder().encode(v)
        let back = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(back == v)
        #expect(back["x"]?.intValue == 10)
        #expect(back["y"]?.doubleValue == 2.5)
        #expect(back["name"]?.stringValue == "Ada")
        #expect(back["ok"]?.boolValue == true)
        #expect(back["none"]?.isNull == true)
        #expect(back["list"]?[1]?.stringValue == "two")
        #expect(back["o"]?["a"]?.intValue == 1)
    }

    @Test func decodesBooleansAndNumbersDistinctly() throws {
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(#"[true, 1, 0, false, 1.5]"#.utf8))
        #expect(v == [true, 1, 0, false, 1.5])
    }

    @Test func wholeNumbersEncodeWithoutFraction() {
        #expect((["x": 10] as JSONValue).description == #"{"x":10}"#)
    }

    @Test func codableBridge() throws {
        struct Pos: Codable, Equatable { let x: Int; let y: Int }
        let v = try JSONValue(encoding: Pos(x: 1, y: 2))
        #expect(v["x"]?.intValue == 1)
        #expect(try v.decode(Pos.self) == Pos(x: 1, y: 2))
    }
}

@Suite struct StatePatchTests {
    @Test func mergeReplacesAndNullDeletes() {
        let merged = StatePatch.merge(["a": 1, "b": ["c": 1]], ["b": ["d": 2], "a": nil, "e": "new"])
        #expect(merged == ["b": ["d": 2], "e": "new"]) // shallow: b is replaced, not deep-merged
    }

    @Test func diffSendsOnlyChangedKeys() {
        let sent: SentState = ["x": .value(1), "y": .value(2)]
        let d = StatePatch.diffAgainstSent(staged: [:], patch: ["x": 1, "y": 3, "z": 4], lastSent: sent, uncertainDeletions: false)
        #expect(d == ["y": 3, "z": 4])
    }

    @Test func deletingAnUnsentKeySendsNothing() {
        let d = StatePatch.diffAgainstSent(staged: [:], patch: ["gone": nil], lastSent: [:], uncertainDeletions: false)
        #expect(d.isEmpty)
        let d2 = StatePatch.diffAgainstSent(staged: [:], patch: ["gone": nil], lastSent: [:], uncertainDeletions: true)
        #expect(d2 == ["gone": nil])
        let d3 = StatePatch.diffAgainstSent(staged: [:], patch: ["x": nil], lastSent: ["x": .value(1)], uncertainDeletions: false)
        #expect(d3 == ["x": nil])
    }

    @Test func stagedChangeBackToSentValueIsDropped() {
        // Staged x=2 (not sent yet), then the game sets x back to 1, which the server already has.
        let d = StatePatch.diffAgainstSent(staged: ["x": 2], patch: ["x": 1], lastSent: ["x": .value(1)], uncertainDeletions: false)
        #expect(d.isEmpty)
    }

    @Test func uncertainValuesAreSentAgain() {
        let sent = StatePatch.uncertain(["x": .value(1)], mine: ["y": 2])
        #expect(sent == ["x": .uncertain, "y": .uncertain])
        let d = StatePatch.diffAgainstSent(staged: [:], patch: ["x": 1], lastSent: sent, uncertainDeletions: true)
        #expect(d == ["x": 1])
        #expect(!StatePatch.sameAsSent(["x": 1], sent))
    }

    @Test func sameAsSent() {
        #expect(StatePatch.sameAsSent(["x": 1, "gone": nil], ["x": .value(1)]))
        #expect(!StatePatch.sameAsSent(["x": 2], ["x": .value(1)]))
        #expect(!StatePatch.sameAsSent(["x": nil], ["x": .value(1)]))
    }
}

@Suite struct BackoffTests {
    @Test func growsAndIsBounded() {
        let b = Backoff()
        #expect(b.ceiling(attempt: 1) == 0.5)
        #expect(b.ceiling(attempt: 2) == 1)
        #expect(b.ceiling(attempt: 5) == 8)
        #expect(b.ceiling(attempt: 6) == 15)
        #expect(b.ceiling(attempt: 1000) == 15)
    }

    @Test func jitterStaysBetweenHalfAndCeiling() {
        let b = Backoff()
        #expect(b.delay(attempt: 3, random: 0) == 1)
        #expect(b.delay(attempt: 3, random: 1) == 2)
        for attempt in 1...20 {
            let d = b.delay(attempt: attempt)
            #expect(d >= b.ceiling(attempt: attempt) / 2 && d <= b.ceiling(attempt: attempt))
        }
    }
}

@Suite struct ErrorTests {
    @Test func playerMessages() {
        #expect(Ludport.MultiplayerError(code: "ROOM_FULL", message: "m", fix: "f").playerMessage == "This room is full. Try another room.")
        #expect(Ludport.MultiplayerError(code: "SOMETHING_NEW", message: "m", fix: "f").playerMessage == "Couldn't connect to the game. Try again in a moment.")
        #expect(Ludport.MultiplayerError(code: "GAME_AT_CAPACITY", message: "m", fix: "f").isCapacity)
        #expect(!Ludport.MultiplayerError(code: "GAME_NOT_FOUND", message: "m", fix: "f").isRetryable)
        #expect(Ludport.MultiplayerError(code: "NODE_UNAVAILABLE", message: "m", fix: "f").isRetryable)
    }

    /// A DNS failure is only NETWORK_BLOCKED (permanent) when the app's entitlements say it may not connect.
    @Test func dnsFailureVersusMissingEntitlement() {
        typealias E = Ludport.MultiplayerError
        let dns = URLError(.cannotFindHost)
        #expect(E.network(dns, sandbox: .allowed).code == "NETWORK_UNAVAILABLE")
        #expect(E.network(dns, sandbox: .unknown).code == "NETWORK_UNAVAILABLE")
        #expect(E.network(dns, sandbox: .allowed).isRetryable)
        #expect(E.network(dns, sandbox: .unknown).isRetryable)
        let blocked = E.network(dns, sandbox: .blocked)
        #expect(blocked.code == "NETWORK_BLOCKED")
        #expect(!blocked.isRetryable)
        #expect(blocked.fix.contains("Outgoing Connections (Client)"))
        // Other failures in a blocked app are not guessed at.
        #expect(E.network(URLError(.timedOut), sandbox: .blocked).code == "NETWORK_UNAVAILABLE")
        // This test process is not sandboxed: its entitlements say so.
        #expect(E.SandboxNetwork.current == .allowed)
    }

    @Test func networkErrorsAreWrapped() {
        let e = Ludport.MultiplayerError.network(URLError(.notConnectedToInternet))
        #expect(e.code == "NETWORK_UNAVAILABLE")
        #expect(e.isRetryable)
    }
}

@Suite struct TrafficTests {
    @Test func window() {
        var a = Ludport.TrafficCounts()
        a.at = Date(timeIntervalSince1970: 0)
        var b = a
        b.at = Date(timeIntervalSince1970: 2)
        b.sentMessages = 10
        b.sentBytes = 1000
        b.reconnects = 1
        let w = Ludport.TrafficWindow(before: a, after: b)
        #expect(w.windowMs == 2000)
        #expect(w.messagesOutPerSec == 5)
        #expect(w.bytesOutPerSec == 500)
        #expect(w.reconnects == 1)
    }
}

/// The room's protocol handling, fed server frames directly (no network).
@MainActor @Suite struct RoomProtocolTests {
    func makeRoom(updateHz: Double? = nil) -> (Ludport.Room, () -> [JSONValue]) {
        let client = Ludport.Client(publicKey: "pk_test", playerStore: Ludport.MemoryPlayerStore())
        let room = Ludport.Room(transport: client, updateHz: updateHz)
        var sent: [JSONValue] = []
        room.testSink = { sent.append(WireText.client($0)) }
        return (room, { sent })
    }

    let welcome = #"{"t":"welcome","v":2,"you":"p_me","room":"ABC","mode":"relay","host":"p_a","players":{"p_a":{"name":"Ann","state":{"x":1}},"p_me":{"name":"Me","state":{}}},"shared":{"round":1},"limits":{"maxPlayers":8,"maxFrameBytes":16384,"maxMessagesPerSecond":30}}"#

    @Test func appliesServerMessages() {
        let (room, _) = makeRoom()
        var events: [String] = []
        room.on { e in
            switch e {
            case .join(let p): events.append("join \(p.id)")
            case .leave(let id): events.append("leave \(id)")
            case .message(let m): events.append("msg \(m.type) \(m.from) \(m.data)")
            case .error(let e): events.append("error \(e.code)")
            default: break
            }
        }
        room.receive(welcome)
        #expect(room.myId == "p_me")
        #expect(room.code == "ABC")
        #expect(room.host == "p_a")
        #expect(!room.isHost)
        #expect(room.players.count == 2)
        #expect(room.others.map(\.id) == ["p_a"])
        #expect(room.shared == ["round": 1])
        #expect(room.limits?.maxPlayers == 8)
        #expect(room.connection == .connected)

        room.receive(#"{"t":"joined","player":{"id":"p_b","name":"Bo"}}"#)
        room.receive(#"{"t":"state","from":"p_a","players":{"p_a":{"x":null,"y":5}},"shared":{"timer":3}}"#)
        #expect(room.player("p_a")?.state == ["y": 5])
        #expect(room.shared == ["round": 1, "timer": 3])
        room.receive(#"{"t":"msg","from":"p_b","type":"wave","data":{"n":1}}"#)
        room.receive(#"{"t":"left","player":"p_a","host":"p_me"}"#)
        #expect(room.isHost)
        #expect(room.players.map(\.id) == ["p_me", "p_b"])
        // Games with plaintextFullPlayers tell a new host on its own; the other new messages are ignored.
        room.receive(#"{"t":"host","host":"p_b"}"#)
        room.receive(#"{"t":"away","player":"p_b"}"#)
        #expect(room.host == "p_b" && !room.isHost)
        room.receive(#"{"t":"error","code":"RATE_LIMITED","message":"slow down","fix":"send less","fatal":false}"#)
        #expect(events == ["join p_b", #"msg wave p_b {"n":1}"#, "leave p_a", "error RATE_LIMITED"])
    }

    /// Same order as the JS SDK: the welcome lists players in the room's join order; later joins are appended.
    @Test func playersKeepTheServersOrder() {
        let (room, _) = makeRoom()
        room.receive(#"{"t":"welcome","v":2,"you":"p_me","room":"ABC","mode":"relay","host":"p_z","players":{"p_z":{"name":"Zed","state":{"players":{"p_x":1}}},"p_b":{"name":"Bo","state":{}},"p_me":{"name":"Me","state":{}}},"shared":{},"limits":{"maxPlayers":8,"maxFrameBytes":16384,"maxMessagesPerSecond":30}}"#)
        #expect(room.players.map(\.id) == ["p_z", "p_b", "p_me"])
        room.receive(#"{"t":"joined","player":{"id":"p_a","name":"Al"}}"#)
        #expect(room.players.map(\.id) == ["p_z", "p_b", "p_me", "p_a"])
    }

    /// A very full room: players who didn't fit in the welcome follow it, with their place in the room's order.
    @Test func playersAfterTheWelcomeGetTheirPlace() {
        let (room, _) = makeRoom()
        room.receive(welcome)
        room.receive(#"{"t":"joined","player":{"id":"p_b","name":"Bo"},"host":"p_a","at":1}"#)
        room.receive(#"{"t":"joined","player":{"id":"p_c","name":"Cy"},"at":99}"#)
        #expect(room.players.map(\.id) == ["p_a", "p_b", "p_me", "p_c"])
    }

    /// Players with a number are named by it, in both directions.
    @Test func usesPlayerNumbers() throws {
        let (room, sent) = makeRoom()
        let ann = "p_0123456789ab" + "cdef01234567"
        room.receive(Data([1, 7, 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45, 0x67]))
        room.receive(welcome.replacingOccurrences(of: "p_a", with: ann))
        room.receive(Data([Wire.Op.state, 7, 0xE1, 0x81, 0x78, 0x05]))
        #expect(room.player(ann)?.state == ["x": 5])
        room.send("hi", to: ann)
        room.send("hi", to: "host")
        #expect(sent().map { $0["to"] } == [7, 0])
        room.send("map", data: .bytes(Data([1, 2])))
        #expect(sent().last?["data"]?.bytesValue == Data([1, 2]))
    }

    @Test func setMineSendsOnlyChanges() {
        let (room, sent) = makeRoom()
        room.receive(welcome)
        room.setMine(["x": 1, "y": 2])
        room.setMine(["x": 1, "y": 2]) // nothing changed: not sent
        room.setMine(["x": 1, "y": 3]) // only y
        room.setMine(["gone": nil]) // never sent: nothing
        room.setMine(["y": nil]) // delete y
        let patches = sent().map { $0["patch"]! }
        #expect(patches == [["x": 1, "y": 2], ["y": 3], ["y": nil]])
        #expect(room.me?.state == ["x": 1])
        #expect(room.traffic().unchangedMine == 0)
        #expect(room.traffic().sentMessages == 3)
    }

    @Test func updateHzCoalesces() async throws {
        let (room, sent) = makeRoom(updateHz: 20)
        room.receive(welcome)
        for i in 1...10 { room.setMine(["x": .number(Double(i))]) }
        #expect(sent().isEmpty)
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(sent().map { $0["patch"]! } == [["x": 10]])
        // Events flush staged state first, so order is kept.
        room.setMine(["x": 11])
        room.send("hit", data: ["damage": 3])
        #expect(sent().suffix(2).map { $0["t"]!.stringValue! } == ["set", "send"])
    }

    @Test func refusedFrameMakesStateUncertain() {
        let (room, sent) = makeRoom()
        room.receive(welcome)
        room.setMine(["x": 1])
        room.receive(#"{"t":"error","code":"RATE_LIMITED","message":"m","fix":"f","fatal":false}"#)
        room.setMine(["x": 1]) // same value, but the server may not have it: send again
        #expect(sent().map { $0["patch"]! } == [["x": 1], ["x": 1]])
        #expect(room.traffic().unchangedMine == 0)
    }

    @Test func sendAndShared() {
        let (room, sent) = makeRoom()
        room.receive(welcome)
        room.send("wave", data: ["n": 1], to: "p_a")
        room.setShared(["round": 2])
        #expect(sent()[0] == ["t": "send", "type": "wave", "data": ["n": 1], "to": "p_a"])
        #expect(sent()[1] == ["t": "set", "scope": "shared", "patch": ["round": 2]])
        #expect(room.shared["round"] == 2)
    }

    @Test func leaveClosesAndEndsStreams() async {
        let (room, sent) = makeRoom()
        room.receive(welcome)
        let stream = room.events()
        room.leave()
        #expect(sent().last == ["t": "leave"])
        #expect(room.connection == .closed)
        var seen: [String] = []
        for await e in stream { if case .closed = e { seen.append("closed") } }
        #expect(seen == ["closed"])
    }
}

/// Runs only with LUDPORT_TEST_KEYCHAIN=1 (writes one item to the login keychain on macOS, then deletes it).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["LUDPORT_TEST_KEYCHAIN"] == "1"))
struct KeychainTests {
    @Test func saveUpdateLoadDelete() {
        let store = Ludport.KeychainPlayerStore(service: "com.ludport.player.tests")
        let key = "pk_keychain_test_\(UUID().uuidString)"
        defer { store.delete(publicKey: key) }
        #expect(store.load(publicKey: key) == nil)
        #expect(store.saveReturningStatus(.init(id: "p_1", secret: "s1"), publicKey: key) == errSecSuccess)
        #expect(store.saveReturningStatus(.init(id: "p_2", secret: "s2"), publicKey: key) == errSecSuccess) // duplicate → update
        #expect(store.load(publicKey: key) == .init(id: "p_2", secret: "s2"))
        store.delete(publicKey: key)
        #expect(store.load(publicKey: key) == nil)
    }
}

@Suite struct ReadmeTests {
    /// The quick start in README.md must be the code in ReadmeQuickStart.swift, which is compiled with these tests.
    @Test func quickStartIsTheCompiledExample() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let package = tests.deletingLastPathComponent().deletingLastPathComponent()
        let readme = try String(contentsOf: package.appendingPathComponent("README.md"), encoding: .utf8)
        let example = try String(contentsOf: tests.appendingPathComponent("ReadmeQuickStart.swift"), encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false).dropFirst().joined(separator: "\n")
        let block = readme.components(separatedBy: "## Quick start\n\n```swift\n")[1].components(separatedBy: "\n```")[0]
        #expect(block + "\n" == example)
    }
}
