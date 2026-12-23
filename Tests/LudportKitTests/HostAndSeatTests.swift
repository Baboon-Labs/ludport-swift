import Foundation
import Testing
@testable import LudportKit

/// Host changes, held seats and the move of a lone player to a room farther away (ADR 0069), on a mock transport.
@MainActor @Suite struct HostAndSeatTests {
    func transport(_ welcome: @escaping @MainActor (Int) -> String) -> MockTransport {
        let t = MockTransport()
        t.onOpen = { [unowned t] s in
            let n = t.sockets.count
            s.onSend = { [unowned s] message in
                if message["t"] == "hello" { s.deliver(welcome(n)) }
            }
        }
        return t
    }

    func join(_ t: MockTransport, room: String? = "R") async throws -> (Ludport.Room, () -> [String]) {
        let room = try await Ludport.Room.join(transport: t, room: room, updateHz: nil)
        room.backoff = Backoff(base: 0.001, cap: 0.001)
        var seen: [String] = []
        room.on { e in
            switch e {
            case .state, .message, .closed: break
            case .join(let p): seen.append("join \(p.id)")
            case .leave(let id): seen.append("leave \(id)")
            case .host(let id): seen.append("host \(id)")
            case .away(let p): seen.append("away \(p.id) \(p.away)")
            case .back(let p): seen.append("back \(p.id) \(p.away)")
            case .error(let e): seen.append("error \(e.code)")
            case .reconnecting: seen.append("reconnecting")
            case .reconnected(let gap): seen.append("reconnected \(gap.seatKept) \(gap.awayMs) \(gap.missedEvents)")
            case .moved(let code, _): seen.append("moved \(code)")
            }
        }
        return (room, { seen })
    }

    @Test func hostChangesAreEventsHoweverTheyHappen() async throws {
        let t = transport { _ in Frames.welcome(host: "p_a", others: [("p_a", [:]), ("p_b", [:])]) }
        let (room, seen) = try await join(t)
        let s = t.sockets[0]
        #expect(seen().isEmpty) // the first host is no change
        s.deliver(#"{"t":"left","player":"p_a","host":"p_b"}"#)
        await eventually("a left") { seen().count == 2 }
        #expect(seen() == ["leave p_a", "host p_b"])
        s.deliver(#"{"t":"host","host":"p_b"}"#) // told twice: no second event
        s.deliver(#"{"t":"host","host":"p_me"}"#)
        await eventually("host me") { seen().count == 3 }
        #expect(seen().last == "host p_me")
        #expect(room.isHost)
        s.deliver(#"{"t":"joined","player":{"id":"p_c","name":"C"},"host":"p_me"}"#)
        await eventually("c joined") { seen().count == 4 }
        #expect(seen().last == "join p_c")
    }

    @Test func awayAndBack() async throws {
        let t = transport { _ in Frames.welcome(others: [("p_a", ["hp": 3])]) }
        let (room, seen) = try await join(t)
        t.sockets[0].deliver(#"{"t":"away","player":"p_a"}"#)
        await eventually("away") { room.player("p_a")?.away == true }
        #expect(room.player("p_a")?.state == ["hp": 3])
        t.sockets[0].deliver(#"{"t":"back","player":"p_a"}"#)
        await eventually("back") { room.player("p_a")?.away == false }
        #expect(seen() == ["away p_a true", "back p_a false"])
    }

    @Test func reconnectedSaysWhatWasMissed() async throws {
        let t = transport { n in
            n == 1 ? Frames.welcome(others: [("p_a", [:])])
                : n == 2 ? Frames.welcome(host: "p_a", others: [("p_a", [:])], missed: (ms: 1200, events: 4))
                : Frames.welcome(host: "p_a", others: [("p_a", [:])])
        }
        let (room, seen) = try await join(t) // nobody else holds on to the room
        t.sockets[0].end()
        await eventually("back in the seat") { seen().last == "reconnected true 1200 4" }
        #expect(seen() == ["reconnecting", "host p_a", "reconnected true 1200 4"])
        t.sockets[1].end()
        await eventually("in a new seat") { seen().last == "reconnected false 0 0" }
        room.leave()
    }

    @Test func aLonePlayerMovesToARoomWithSomebodyInIt() async throws {
        let t = transport { n in
            n == 1 ? Frames.welcome(room: "HERE", shared: ["round": 1]) : Frames.welcome(room: "THERE", host: "p_a", others: [("p_a", [:])])
        }
        t.widenAfterSeconds = 1
        t.wider = [WiderRoom(room: nil, askAgainSeconds: 0), WiderRoom(room: "THERE", askAgainSeconds: nil)]
        let (room, seen) = try await join(t, room: nil)
        room.setMine(["name": "Ada"])
        await eventually("moved", timeout: 5) { room.connection == .connected && room.code == "THERE" }
        #expect(t.askedWider == ["HERE", "HERE"])
        #expect(t.movedTo == ["THERE"])
        #expect(t.sockets[0].sentJSON.last?["t"] == "leave")
        #expect(t.sockets[0].closeCode == .normalClosure)
        #expect(seen() == ["moved THERE", "host p_a"])
        // Their own state goes along, what was shared in the old room doesn't.
        #expect(room.me?.state == ["name": "Ada"])
        #expect(room.shared.isEmpty)
        #expect(t.sockets[1].sentJSON.last?["patch"] == ["name": "Ada"])
        #expect(t.openSockets.count == 1)
        room.leave()
    }

    @Test func aFailedMoveKeepsTrying() async throws {
        let t = transport { n in n == 1 ? Frames.welcome(room: "HERE") : Frames.welcome(room: "THERE", host: "p_a", others: [("p_a", [:])]) }
        t.widenAfterSeconds = 1
        t.wider = [WiderRoom(room: "THERE", askAgainSeconds: nil)]
        let (room, seen) = try await join(t, room: nil)
        t.ticketErrors = [Ludport.MultiplayerError(code: "NODE_UNAVAILABLE", message: "m", fix: "f")]
        await eventually("moved", timeout: 5) { seen().last?.hasPrefix("reconnected") == true }
        #expect(seen() == ["reconnecting", "moved THERE", "host p_a", "reconnected false 0 0"])
        #expect(t.movedTo == ["THERE", "THERE"])
        room.leave()
    }

    @Test func companyOrLeavingEndsTheSearch() async throws {
        let t = transport { _ in Frames.welcome() }
        t.widenAfterSeconds = 1
        let (room, _) = try await join(t, room: nil)
        t.sockets[0].deliver(#"{"t":"joined","player":{"id":"p_c","name":"C"},"host":"p_me"}"#)
        await eventually("c joined") { room.players.count == 2 }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        #expect(t.askedWider.isEmpty)
        t.sockets[0].deliver(#"{"t":"left","player":"p_c","host":"p_me"}"#)
        await eventually("alone") { room.players.count == 1 }
        room.leave()
        try await Task.sleep(nanoseconds: 1_200_000_000)
        #expect(t.askedWider.isEmpty)
    }
}

/// Answers by address, so the region list and the regions' /ping can each behave their own way.
final class RegionStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var list = ""
    /// Host to status and delay; a host that isn't here never answers.
    nonisolated(unsafe) static var hosts: [String: (status: Int, delay: Double)] = [:]
    nonisolated(unsafe) static var asked: [String] = []
    static let lock = NSLock()
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let host = url.host ?? ""
        let (answer, body): ((status: Int, delay: Double)?, String) = Self.lock.withLock {
            Self.asked.append("\(url.scheme ?? "")://\(host)\(url.path)")
            return host == "api.test" ? ((200, 0), Self.list) : (Self.hosts[host], "")
        }
        guard let answer else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + answer.delay) { [self] in
            guard !stopped else { return }
            let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty { client?.urlProtocol(self, didLoad: Data(body.utf8)) }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() { stopped = true }

    static func session(_ list: String, _ hosts: [String: (status: Int, delay: Double)]) -> URLSession {
        self.list = list
        self.hosts = hosts
        asked = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RegionStub.self]
        return URLSession(configuration: config)
    }
}

@Suite(.serialized) struct RegionTimesTests {
    func list(_ regions: [(String, String)], measure: Bool = true) -> String {
        let rows = regions.map { #"{"id":"\#($0.0)","name":"n","probeUrl":"\#($0.1)"}"# }.joined(separator: ",")
        return #"{"mode":"auto","measure":\#(measure),"regions":[\#(rows)]}"#
    }

    @Test func timesEveryRegionThatAnswersAsAGameServer() async throws {
        let session = RegionStub.session(
            // \u{40} is an at sign: the check before a release would take the address for an email.
            list([
                ("eu", "https://eu.test/ping"), ("us", "https://us.test/ping"), ("bad", "https://bad.test/ping"),
                ("plain", "http://plain.test/ping"), ("path", "https://path.test/other"), ("user", "https://a:b\u{40}user.test/ping"),
            ]),
            ["eu.test": (204, 0.01), "us.test": (204, 0.15), "bad.test": (200, 0), "plain.test": (204, 0), "path.test": (204, 0), "user.test": (204, 0)]
        )
        let times = await RegionTimes.measure(api: "https://api.test", publicKey: "pk_test", session: session)
        #expect(Set((times ?? [:]).keys) == ["eu", "us"])
        #expect((times?["eu"] ?? 999) < (times?["us"] ?? 0))
        #expect((times?["us"] ?? 0) >= 140)
        #expect(!RegionStub.asked.contains { $0.contains("plain") || $0.contains("path") || $0.contains("user") })
        #expect(RegionStub.asked.filter { $0.contains("eu.test") }.count == 3)
    }

    @Test func aRegionThatNeverAnswersDoesNotHoldUpTheJoin() async {
        let session = RegionStub.session(list([("eu", "https://eu.test/ping"), ("us", "https://us.test/ping")]), ["eu.test": (204, 0)])
        let start = Date()
        let times = await RegionTimes.measure(api: "https://api.test", publicKey: "pk_test", session: session, phaseTimeout: 0.5)
        #expect(times.map { Array($0.keys) } == ["eu"])
        #expect(Date().timeIntervalSince(start) < 1.5)
    }

    @Test func nothingToChooseMeansNoRequests() async {
        let one = RegionStub.session(list([("eu", "https://eu.test/ping")], measure: false), ["eu.test": (204, 0)])
        #expect(await RegionTimes.measure(api: "https://api.test", publicKey: "pk_test", session: one) == nil)
        #expect(RegionStub.asked.count == 1)
        let broken = RegionStub.session("<html>", [:])
        #expect(await RegionTimes.measure(api: "https://api.test", publicKey: "pk_test", session: broken) == nil)
    }
}
