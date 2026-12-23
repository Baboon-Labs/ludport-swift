import Foundation

/// The room's time: milliseconds since the room opened, the same on every device. Measured with a few pings right after
/// joining and one every ten seconds, but only once the game uses it. The same way of measuring as Ludport's other
/// libraries, and the same shared key for a common start. Every `now` is this device's own clock in milliseconds.
struct RoomClock {
    /// Shared key of the common start: { at: room time, in: ms from when it was set }.
    static let startKey = "_go"
    static let longestStart = 600_000.0

    private static let samples = 6
    /// Answers to use the clock, and to go over to one ping every ten seconds: fewer when they come evenly.
    private static let readyAfter = (even: 3, uneven: 5)
    private static let first = (even: 5, uneven: 8)
    /// Between the quickest and the slowest answer; above it a connection counts as uneven.
    private static let uneven = 100.0
    private static let betweenFirst = 20.0
    private static let between = 10_000.0
    /// The same in a game that shows the ping, so that it follows the connection.
    private static let betweenShown = 3000.0
    private static let noAnswer = 3000.0
    private static let notSent = 100.0
    private static let slept = 5000.0
    /// This much less than expected after a reconnect: the room was opened anew, and its time with it.
    private static let otherRoom = 2000.0

    private struct Answer {
        let offset: Double
        let trip: Double
        let at: Double
    }

    private struct Start {
        /// Room time, nil from a device that didn't know it.
        let at: Double?
        let wait: Double
        /// This device's time, nil when it was set before this player joined.
        let here: Double?
    }

    /// The game uses the time. Without that not a single ping is sent for it.
    private(set) var wanted = false
    /// The room's time was measured on this connection.
    private(set) var ready = false
    /// It was measured at all. After a dropout the time goes on from there.
    private(set) var known = false
    /// When `poll` wants to be called next.
    private(set) var nextAt = 0.0

    private var connected = false
    private var pingShown = false
    private var offset = 0.0
    private var target = 0.0
    private var answers: [Answer] = []
    private var answered = 0
    private var number = 0
    private var askedAt = 0.0
    private var lastRead = 0.0
    private var lastTime = -Double.infinity
    private var start: Start?

    mutating func want() {
        guard !wanted else { return }
        wanted = true
        measure()
    }

    mutating func welcome(_ shared: JSONObject, now: Double) {
        connected = true
        if shared[Self.startKey] != nil { sharedChanged(shared, now: now, old: true) } else { start = nil }
        measure()
    }

    mutating func lost() {
        connected = false
        ready = false
    }

    /// The last few round trips on this connection in milliseconds, oldest first.
    var trips: [Double] { answers.map(\.trip) }

    /// The game shows the ping: measure it, and more often.
    mutating func wantPing() {
        pingShown = true
        want()
    }

    /// The usual round trip in milliseconds: the middle one of the last few, so a single hiccup doesn't show. Nil until
    /// measured.
    var ping: Int? {
        let sorted = trips.sorted()
        guard !sorted.isEmpty else { return nil }
        return Int(((sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2).rounded())
    }

    /// The player is on the way to another room, which has its own time and start.
    mutating func forget() {
        known = false
        start = nil
    }

    private mutating func measure() {
        ready = false
        answers = []
        answered = 0
        nextAt = 0
    }

    /// The number of a ping to send now, or nil when it isn't time. Follow it with `notSent` if it couldn't be sent.
    mutating func poll(now: Double) -> Int? {
        guard wanted, connected, now >= nextAt else { return nil }
        // The device slept: what was measured before may be off.
        if nextAt > 0, now - nextAt > Self.slept { measure() }
        number += 1
        askedAt = now
        nextAt = now + Self.noAnswer
        return number
    }

    mutating func notSent(now: Double) { nextAt = now + Self.notSent }

    mutating func pong(_ n: Int?, roomTime: Double?, now: Double) {
        guard n == number, connected, let roomTime else { return }
        number += 1 // an answer counts once
        let trip = now - askedAt
        answers.append(Answer(offset: roomTime + trip / 2 - now, trip: trip, at: now))
        if answers.count > Self.samples { answers.removeFirst() }
        answered += 1
        let even = trips.max()! - trips.min()! <= Self.uneven
        nextAt = now + (answered < (even ? Self.first.even : Self.first.uneven) ? Self.betweenFirst : pingShown ? Self.betweenShown : Self.between)
        if !ready, answered < (even ? Self.readyAfter.even : Self.readyAfter.uneven) { return }
        useAll(now)
        if ready { return }
        ready = true
        if known, target - offset < -Self.otherRoom { known = false }
        if known { return }
        known = true
        offset = target
        lastRead = now
        lastTime = -.infinity
    }

    /// The room's time lies between what the server said when the ping left and when the answer came. Every answer is
    /// right at once, so what they have in common is much narrower than the quickest one alone.
    private mutating func useAll(_ now: Double) {
        var low = -Double.infinity
        var high = Double.infinity
        for a in answers {
            // Clocks drift apart by up to 100 ms in 1,000 seconds, and the server's time is in whole milliseconds.
            let around = a.trip / 2 + (now - a.at) / 10_000 + 1
            low = max(low, a.offset - around)
            high = min(high, a.offset + around)
        }
        target = low <= high ? (low + high) / 2 : answers.min { $0.trip < $1.trip }!.offset
    }

    /// Room time at a moment of this device's clock close to now, nil until `known`. It never goes back while the room lives.
    mutating func at(_ now: Double) -> Double? {
        guard known else { return nil }
        let passed = max(0, now - lastRead)
        if passed > 0 {
            // Little by little to the measured time, 5% faster or slower, so nothing jumps. Far off: sooner.
            let off = target - offset
            let most = off > 250 ? off : off < -250 ? passed / 2 : passed / 20
            offset += max(-most, min(most, off))
            lastRead = now
            lastTime = max(lastTime, now + offset)
        }
        return now >= lastRead ? max(now + offset, lastTime) : now + offset
    }

    /// Shared state arrived, or this player changed it. `old`: it may have been set a while ago.
    mutating func sharedChanged(_ patch: JSONObject, now: Double, old: Bool = false) {
        guard let go = patch[Self.startKey] else { return }
        guard let wait = go["in"]?.doubleValue, wait >= 0, wait <= Self.longestStart else {
            start = nil
            return
        }
        let at = go["at"]?.doubleValue
        // The same one again, after a reconnect or as a correction: no news.
        if let at, start?.at == at { return }
        want()
        start = Start(at: at, wait: wait, here: old ? nil : now + wait)
    }

    /// Milliseconds until the common start, negative after it, nil when none is set (or not known yet).
    mutating func untilStart(now: Double) -> Double? {
        guard let s = start else { return nil }
        if let startsAt = s.at, let time = at(now) {
            let left = startsAt - time
            if left <= s.wait + 5000 { return left }
            // Further away than when it was set: a kept world opened again and its time began anew. That start is over.
            start = nil
            return nil
        }
        return s.here.map { $0 - now }
    }
}
