import Foundation

extension Ludport {
    /// How `room.smoothed()` draws a player.
    public struct SmoothOptions: Sendable, Equatable {
        /// Draw the player where they are now instead of a little in the past. For cars, ships and other things with
        /// momentum, whose game joins with `sendTimes`; other players are drawn as without it. Someone who stops at once,
        /// like a player on foot or a car that hits a wall, overshoots for a moment: leave it off for players on foot.
        public var now: Bool
        /// Keys that hold angles in radians: they turn the short way round.
        public var angles: Set<String>
        /// A jump bigger than this is a teleport and isn't smoothed.
        public var snap: Double?
        /// Without `now`: go on along the last movement for up to this long when the next update is late. 50 suits fast games.
        public var extrapolateMs: Double
        /// Without `now`: how far in the past to draw. Leave it out to learn it from the connection.
        public var delayMs: Double?

        public init(now: Bool = false, angles: Set<String> = [], snap: Double? = nil, extrapolateMs: Double = 0, delayMs: Double? = nil) {
            self.now = now
            self.angles = angles
            self.snap = snap
            self.extrapolateMs = extrapolateMs
            self.delayMs = delayMs
        }

        func short(_ key: String, _ d: Double) -> Double {
            angles.contains(key) ? d.remainder(dividingBy: 2 * .pi) : d
        }

        func teleport(_ d: Double) -> Bool { snap.map { abs(d) > $0 } ?? false }
    }
}

private func numbers(in state: JSONObject) -> [String: Double] {
    var out: [String: Double] = [:]
    for (k, v) in state where k != Ahead.timeKey {
        if let n = v.doubleValue, n.isFinite { out[k] = n }
    }
    return out
}

/// Smooth movement for one other player: keeps the last second of their numbers with arrival times, learns how often
/// updates arrive and how much that varies, and reads the state at now minus that much. The same way of smoothing as
/// Ludport's other libraries. Times are this device's, in milliseconds.
struct Track {
    private static let startInterval = 50.0
    private static let maxDelay = 250.0
    /// Gaps longer than this mean the player stood still.
    private static let stillGap = 250.0
    private static let learn = 0.05
    private static let gapWindow = 60
    private static let delayMargin = 5.0
    private static let delayQuantile = 0.8
    private static let maxHoldup = 150.0

    private var samples: [(at: Double, values: [String: Double])] = []
    /// For recent updates: arrival time minus the previous update's time, newest last.
    private var leads: [Double] = []
    /// Recent gaps between arrivals while the player moved, newest last.
    private var gaps: [Double] = []
    private var lastArrival: Double?
    private(set) var delay = Track.startInterval

    mutating func push(_ state: JSONObject, now: Double) {
        let values = numbers(in: state)
        var at = now
        if let newest = samples.last {
            if newest.values == values { return }
            let gap = now - newest.at
            if gap < Self.stillGap {
                Self.remember(&gaps, now - (lastArrival ?? now))
                // Updates leave the other player at a steady pace, but the network delivers some late and the ones behind
                // them in a bunch. Give each the time it would have arrived at without the hold-up, so they don't play back
                // all at once.
                at = min(now, max(now - Self.maxHoldup, newest.at + Self.quantile(gaps, 0.5)))
                Self.remember(&leads, now - newest.at)
                // Draw far enough behind that the next update has nearly always arrived, moving there a little at a time.
                let target = min(Self.maxDelay, Self.quantile(leads, Self.delayQuantile) + Self.delayMargin)
                delay += (target - delay) * Self.learn
            } else {
                // The player stood still: start the next movement from where it stopped, one delay ago.
                samples = [(now - min(gap, delay), newest.values)]
            }
        }
        lastArrival = now
        samples.append((at, values))
        while samples.count > 2, samples[0].at < now - 1000 { samples.removeFirst() }
    }

    func read(_ state: JSONObject, now: Double, _ options: Ludport.SmoothOptions) -> JSONObject {
        var out = state
        out[Ahead.timeKey] = nil
        guard !samples.isEmpty else { return out }
        let at = now - (options.delayMs ?? delay)
        var i = samples.count - 1
        while i > 0, samples[i - 1].at > at { i -= 1 }
        let a = samples[max(0, i - 1)]
        let b = samples[i]
        let span = b.at - a.at
        var f = span > 0 ? min(1, max(0, (at - a.at) / span)) : 1
        // Past the newest update: carry on along the last movement for up to extrapolateMs, then ease back to the newest
        // values over the same time.
        let ahead = max(0, options.extrapolateMs)
        let past = at - b.at
        if ahead > 0, span > 0, i == samples.count - 1, past > 0 {
            f = 1 + (past <= ahead ? past : max(0, 2 * ahead - past)) / span
        }
        for (k, to) in b.values {
            guard let from = a.values[k], state[k]?.doubleValue != nil else { continue }
            let d = options.short(k, to - from)
            out[k] = .number(options.teleport(d) ? to : from + d * f)
        }
        return out
    }

    private static func remember(_ list: inout [Double], _ value: Double) {
        list.append(value)
        if list.count > gapWindow { list.removeFirst() }
    }

    private static func quantile(_ values: [Double], _ q: Double) -> Double {
        guard !values.isEmpty else { return startInterval }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
    }
}

/// Where one other player is now. Their updates say when they were where; this carries the movement on from there to the
/// present at the same speed, and fades every correction in so that nothing jumps. Times are the room's, in milliseconds.
struct Ahead {
    /// A player's own state key with the room time at which their values were true.
    static let timeKey = "_rt"
    /// How long a movement goes on without news before it stands still.
    private static let maxAhead = 250.0
    /// How fast a correction fades: after this long, a third of it is left.
    private static let fade = 100.0
    /// Updates further apart than this say nothing about the speed now: the player stood still, or came back.
    private static let stillGap = 400.0

    private var last: (t: Double, values: [String: Double])?
    private var before: (t: Double, values: [String: Double])?
    private var off: [String: Double] = [:]
    private var offAt = 0.0
    private var options = Ludport.SmoothOptions()

    /// New values that were true at room time `t`, seen at room time `now`.
    mutating func push(_ state: JSONObject, t: Double, now: Double) {
        if last?.t == t { return }
        var was: [String: Double] = [:]
        if let last, t > last.t {
            was = shown(now)
            before = last
        } else {
            before = nil // the first one, or the room was opened anew
        }
        last = (t, numbers(in: state))
        off = [:]
        offAt = now
        for (k, x) in last!.values {
            guard let old = was[k] else { continue }
            let d = options.short(k, old - moved(k, x, now))
            if !options.teleport(d) { off[k] = d }
        }
    }

    /// The state to draw at room time `now`, or nil before the first update with a time.
    mutating func read(_ state: JSONObject, now: Double, _ options: Ludport.SmoothOptions) -> JSONObject? {
        guard last != nil else { return nil }
        self.options = options
        var out = state
        out[Self.timeKey] = nil
        for (k, v) in shown(now) where state[k]?.doubleValue != nil { out[k] = .number(v) }
        return out
    }

    /// At the speed between the last two updates. A steady turn or braking isn't guessed any further: rounded positions
    /// and crashes would throw it off by many metres.
    private func moved(_ key: String, _ x: Double, _ now: Double) -> Double {
        guard let last, let before, let from = before.values[key] else { return x }
        let gap = last.t - before.t
        let d = options.short(key, x - from)
        if gap > Self.stillGap || options.teleport(d) { return x }
        return x + d / gap * min(Self.maxAhead, max(0, now - last.t))
    }

    private func shown(_ now: Double) -> [String: Double] {
        guard let last else { return [:] }
        let left = exp(-max(0, now - offAt) / Self.fade)
        var out: [String: Double] = [:]
        for (k, x) in last.values { out[k] = moved(k, x, now) + (off[k] ?? 0) * left }
        return out
    }
}
