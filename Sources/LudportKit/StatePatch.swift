import Foundation

// State patches: the same rules as the Ludport JavaScript SDK. A patch is shallow: each top-level key
// replaces the old value, and a null value deletes the key.

/// What the server last received for one key of this player's state.
enum SentValue: Equatable, Sendable {
    case value(JSONValue)
    /// The server may have refused a frame (rate limit, size): the value must be sent again even if equal.
    case uncertain
}

typealias SentState = [String: SentValue]

enum StatePatch {
    /// Applies a shallow patch: each key replaces the old value, null deletes the key.
    static func merge(_ target: JSONObject, _ patch: JSONObject) -> JSONObject {
        var next = target
        for (k, v) in patch {
            if v.isNull { next.removeValue(forKey: k) } else { next[k] = v }
        }
        return next
    }

    /// Records a patch as sent.
    static func mergeSent(_ target: SentState, _ patch: JSONObject) -> SentState {
        var next = target
        for (k, v) in patch {
            if v.isNull { next.removeValue(forKey: k) } else { next[k] = .value(v) }
        }
        return next
    }

    static func sent(from state: JSONObject) -> SentState { state.mapValues { .value($0) } }

    /// The part of `staged` + `patch` that differs from what the server last received. Deleting a key the server
    /// never had sends nothing (unless deletions are uncertain); setting a key to the value it already has sends nothing.
    static func diffAgainstSent(staged: JSONObject, patch: JSONObject, lastSent: SentState, uncertainDeletions: Bool) -> JSONObject {
        var next = staged
        for (k, v) in patch {
            let prev = lastSent[k]
            if v.isNull {
                if prev != nil || uncertainDeletions { next[k] = .null } else { next.removeValue(forKey: k) }
            } else if case .value(let old)? = prev, old == v {
                next.removeValue(forKey: k)
            } else {
                next[k] = v
            }
        }
        return next
    }

    /// True when applying the patch would not change what the server last received.
    static func sameAsSent(_ patch: JSONObject, _ lastSent: SentState) -> Bool {
        for (k, v) in patch {
            let prev = lastSent[k]
            if v.isNull {
                if prev != nil { return false }
                continue
            }
            guard case .value(let old)? = prev, old == v else { return false }
        }
        return true
    }

    /// Marks every key as uncertain after the server refused a frame.
    static func uncertain(_ lastSent: SentState, mine: JSONObject?) -> SentState {
        var out = SentState()
        for k in lastSent.keys { out[k] = .uncertain }
        for k in (mine ?? [:]).keys { out[k] = .uncertain }
        return out
    }
}

/// Bounded exponential backoff with jitter for reconnects: 0.5 s, 1 s, 2 s … up to 15 s, each delay picked at random
/// between half and all of that step, so many players dropped at once don't all come back in the same instant.
public struct Backoff: Sendable {
    public var base: Double = 0.5
    public var cap: Double = 15

    public init(base: Double = 0.5, cap: Double = 15) {
        self.base = base
        self.cap = cap
    }

    /// The upper bound for an attempt (1-based).
    public func ceiling(attempt: Int) -> Double {
        let exponent = Double(max(0, min(attempt - 1, 30)))
        return min(cap, base * pow(2, exponent))
    }

    /// The delay in seconds for an attempt (1-based). `random` is a number in 0...1 (default: random).
    public func delay(attempt: Int, random: Double = Double.random(in: 0...1)) -> Double {
        let c = ceiling(attempt: attempt)
        return c / 2 + c / 2 * min(1, max(0, random))
    }
}
