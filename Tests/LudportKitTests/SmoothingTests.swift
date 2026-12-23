import Foundation
import Testing
@testable import LudportKit

/// Smooth movement, drawing players where they are now, and the room's clock, without a network.
@Suite struct SmoothingTests {
    func close(_ got: Double?, _ want: Double, _ off: Double) -> Bool { got.map { abs($0 - want) <= off } ?? false }

    @Test func movesBetweenUpdates() {
        var track = Track()
        for i in 0..<40 { track.push(["x": .number(Double(i) * 10), "name": "a"], now: Double(i) * 100) }
        #expect(track.delay > 60 && track.delay < 110)
        let state: JSONObject = ["x": 390, "name": "a"]
        #expect(close(track.read(state, now: 3920, .init())["x"]?.doubleValue, (3920 - track.delay) / 10, 0.001))
        #expect(track.read(state, now: 3920, .init())["name"] == "a")
        #expect(close(track.read(state, now: 9000, .init())["x"]?.doubleValue, 390, 0.001))
        #expect(close(track.read(state, now: 3950, .init(extrapolateMs: 50, delayMs: 0))["x"]?.doubleValue, 395, 0.001))
        #expect(close(track.read(state, now: 3920, .init(snap: 5))["x"]?.doubleValue, 390, 0.001), "a teleport isn't smoothed")
    }

    @Test func drawsWherePlayersAreNow() {
        // 180 km/h, 15 updates a second, each 30 ms under way.
        var ahead = Ahead()
        var state: JSONObject = [:]
        for i in 0..<10 {
            let t = Double(i) * 66
            state = ["x": .number(t * 0.05), "_rt": .number(t)]
            ahead.push(state, t: t, now: t + 30)
        }
        let now = 9 * 66.0 + 60
        let drawn = ahead.read(state, now: now, .init(now: true))
        #expect(close(drawn?["x"]?.doubleValue, now * 0.05, 0.05))
        #expect(drawn?["_rt"] == nil)
        #expect(close(ahead.read(state, now: now + 5000, .init())?["x"]?.doubleValue, (9 * 66 + 250) * 0.05, 0.001), "not further than 250 ms")
        let before = ahead.read(state, now: now, .init())!["x"]!.doubleValue!
        ahead.push(state, t: 660, now: now)
        #expect(close(ahead.read(state, now: now, .init())?["x"]?.doubleValue, before, 0.001), "a correction doesn't jump")
        #expect(close(ahead.read(state, now: now + 1000, .init())?["x"]?.doubleValue, state["x"]!.doubleValue!, 0.001))
    }

    @Test func anglesTurnTheShortWayRound() {
        let turning: JSONObject = ["a": -3.1]
        var track = Track()
        track.push(["a": 3.1], now: 0)
        track.push(turning, now: 100)
        #expect(abs(track.read(turning, now: 150, .init(angles: ["a"], delayMs: 100))["a"]!.doubleValue!) > 3.1)
        var ahead = Ahead()
        ahead.push(["a": 3.1], t: 0, now: 0)
        _ = ahead.read(turning, now: 0, .init(angles: ["a"]))
        ahead.push(turning, t: 100, now: 100)
        #expect(close(ahead.read(turning, now: 2000, .init(angles: ["a"]))?["a"]?.doubleValue, -3.1 + 2.5 * 0.0832, 0.01))
    }

    /// Answers take 20 to 50 ms, more one way than the other, on a device 1,000,000 ms off. Returns the largest error.
    func run(_ clock: inout RoomClock, _ from: Int, _ to: Int, asked: inout Int) -> Double {
        var underWay: [(n: Int, time: Double, at: Double)] = []
        var worst = 0.0
        var last = -Double.infinity
        for ms in stride(from: from, to: to, by: 5) {
            let now = Double(ms)
            while let p = underWay.first, p.at <= now {
                underWay.removeFirst()
                clock.pong(p.n, roomTime: p.time, now: now)
            }
            if let n = clock.poll(now: now) {
                let out = Double.random(in: 10...25)
                underWay.append((n, (now + out + 1_000_000).rounded(.down), now + out + Double.random(in: 10...25)))
                asked += 1
            }
            guard let t = clock.at(now) else { continue }
            #expect(t >= last, "the time never goes back")
            last = t
            worst = max(worst, abs(t - now - 1_000_000))
        }
        return worst
    }

    @Test func everyDeviceKnowsTheRoomsTime() {
        var clock = RoomClock()
        var asked = 0
        clock.welcome([:], now: 0)
        _ = run(&clock, 0, 1000, asked: &asked)
        #expect(asked == 0, "no ping before the game wants the time")
        clock.want()
        let worst = run(&clock, 1000, 31_000, asked: &asked)
        #expect(clock.ready && worst < 12)
        #expect((7...11).contains(asked), "a few pings, then one every ten seconds")
        #expect(clock.trips.count == 6)
        asked = 0
        clock.wantPing()
        #expect((30...50).contains(clock.ping ?? 0), "the usual round trip")
        _ = run(&clock, 31_000, 61_000, asked: &asked)
        #expect((9...11).contains(asked), "every three seconds once the ping is shown")
        clock.lost()
        #expect(close(clock.at(62_000), 1_062_000, 12), "goes on while the connection is away")
        clock.forget()
        #expect(!clock.known, "another room has its own time")
    }

    @Test func everyoneStartsTogether() {
        var clock = RoomClock()
        var asked = 0
        #expect(clock.untilStart(now: 0) == nil)
        clock.welcome([:], now: 0)
        clock.sharedChanged(["_go": ["at": 1_003_000, "in": 3000]], now: 0)
        #expect(clock.untilStart(now: 1000) == 2000)
        _ = run(&clock, 1000, 2000, asked: &asked)
        #expect(close(clock.untilStart(now: 2000), 1000, 12))
        #expect(close(clock.untilStart(now: 8000), -5000, 12), "on after the start")
        clock.sharedChanged(["_go": nil], now: 8000)
        #expect(clock.untilStart(now: 8000) == nil)
        clock.sharedChanged(["_go": ["at": "x", "in": -1]], now: 8000)
        #expect(clock.untilStart(now: 8000) == nil)
    }
}

@MainActor @Suite struct SendTimesTests {
    @Test func saysWhenAndThatYouStandStill() async {
        let t = MockTransport()
        let from = ProcessInfo.processInfo.systemUptime
        let roomTime = { (ProcessInfo.processInfo.systemUptime - from) * 1000 + 500 }
        t.onOpen = { s in
            s.onSend = { [weak s] m in
                if m["t"] == "hello" { s?.deliver(Frames.welcome(others: [("p_a", ["x": 1, "_rt": 400])])) }
                if m["t"] == "ping" { s?.deliver(#"{"t":"pong","n":\#(m["n"]!.intValue!),"time":\#(Int(roomTime()))}"#) }
            }
        }
        guard let room = try? await Ludport.Room.join(transport: t, room: "R", updateHz: nil, sendTimes: true) else {
            Issue.record("could not join")
            return
        }
        await eventually("the room's time") { room.time > 0 }
        #expect(abs(room.time - roomTime()) < 30)
        room.setMine(["x": 1])
        let patches = { t.sockets[0].sentJSON.filter { $0["t"] == "set" && $0["scope"] == "me" }.compactMap { $0["patch"]?.objectValue } }
        #expect(patches().last?["x"] == 1)
        #expect(abs((patches().last?["_rt"]?.doubleValue ?? 0) - room.time) < 30)
        // Nothing changes any more: said once, and then never again.
        await eventually("says that you stand still") { patches().count == 2 }
        #expect(patches().last.map { Array($0.keys) } == ["_rt"])
        try? await Task.sleep(nanoseconds: 700_000_000)
        #expect(patches().count == 2)
        let drawn = room.smoothed(room.others[0], .init(now: true))
        #expect(Array(drawn.keys) == ["x"])
        room.startIn(ms: 3000)
        #expect(abs((room.untilStart ?? 0) - 3000) < 30)
        #expect(room.shared["_go"]?["in"] == 3000)
        room.startIn(ms: nil)
        #expect(room.untilStart == nil)
        room.leave()
    }
}
