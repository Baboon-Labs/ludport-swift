import Foundation
import Testing
@testable import LudportKit

/// Global leaderboards (ADR 0049) against scripted answers. The same calls run against a real stack in
/// SavedDataIntegrationTests when one is configured.
@MainActor
struct LeaderboardTests {
    private let base = "/v1/leaderboards/pk_test"

    private func boards(_ t: FakeTransport, name: String? = "Ada") -> Ludport.Leaderboards {
        Ludport.Leaderboards(transport: t, name: name)
    }

    private func standing(_ rank: Int, _ name: String, _ score: Double, you: Bool = false) -> JSONValue {
        var o: JSONObject = ["rank": .number(Double(rank)), "name": .string(name), "score": .number(score),
                             "achievedAt": "2026-12-22T00:00:00.000Z"]
        if you { o["you"] = .bool(true) }
        return .object(o)
    }

    private func stored(improved: Bool = true, replayed: Bool = false) -> JSONValue {
        var o: JSONObject = ["improved": .bool(improved), "you": standing(2, "Ada", 1200.5), "entries": 9]
        if replayed { o["replayed"] = .bool(true) }
        return .object(o)
    }

    private var page: JSONValue {
        ["board": ["id": "high-scores", "name": "High scores", "best": "highest", "format": "number", "minScore": 0,
                   "maxScore": .null, "entries": 2, "createdAt": "2026-12-22T00:00:00.000Z", "resetAt": .null],
         "top": [standing(1, "Bo", 300), standing(2, "Ada", 200, you: true)],
         "you": standing(2, "Ada", 200)]
    }

    @Test func submitRetriesALostAnswerWithTheSameOperationId() async throws {
        let t = FakeTransport()
        t.networkFailsRemaining = 1
        t.script = [FakeTransport.http(503, FakeTransport.error("LEADERBOARD_BUSY")), FakeTransport.ok(stored(replayed: true))]
        let r = try await boards(t).submit("high-scores", score: 1200.5)
        #expect(r.improved && r.replayed == true)
        #expect(r.you.rank == 2 && r.you.score == 1200.5 && r.entries == 9)
        #expect(t.requests.count == 3)
        #expect(Set(t.requests.map(\.op)).count == 1)
        #expect(t.requests[0].op?.hasPrefix("op_") == true)
        #expect(t.requests[0].path == "\(base)/high-scores/scores")
        #expect(t.requests[0].body == ["score": 1200.5, "name": "Ada"])
        #expect(t.requests[0].auth?.hasPrefix("Player p_1:") == true)
    }

    @Test func submitSendsTheGivenNameOrNone() async throws {
        let t = FakeTransport()
        t.script = [FakeTransport.ok(stored()), FakeTransport.ok(stored(improved: false))]
        try await boards(t).submit("laps", score: 61_000, name: "Speedy")
        #expect(t.requests[0].body == ["score": 61_000, "name": "Speedy"])
        #expect(try await boards(t, name: nil).submit("laps", score: 70_000).improved == false)
        #expect(t.requests[1].body == ["score": 70_000])
    }

    @Test func anUnknownOutcomeAndARefusalAreDifferentErrors() async throws {
        let t = FakeTransport()
        t.networkFailsRemaining = 5
        await #expect { try await boards(t).submit("high-scores", score: 1) } throws: {
            ($0 as? Ludport.MultiplayerError)?.code == "LEADERBOARD_UNREACHABLE"
        }
        let blocked = FakeTransport()
        blocked.script = [FakeTransport.http(403, FakeTransport.error("LEADERBOARD_PLAYER_BLOCKED"))]
        await #expect { try await boards(blocked).submit("high-scores", score: 1) } throws: {
            ($0 as? Ludport.MultiplayerError)?.code == "LEADERBOARD_PLAYER_BLOCKED"
        }
        #expect(blocked.requests.count == 1)
    }

    @Test func aGameWithoutLeaderboardsSaysSo() async throws {
        let t = FakeTransport()
        t.playerError = Ludport.MultiplayerError(code: "SAVED_DATA_OFF", message: "m", fix: "f")
        await #expect { try await boards(t).submit("high-scores", score: 1) } throws: {
            ($0 as? Ludport.MultiplayerError)?.code == "LEADERBOARDS_OFF"
        }
        #expect(t.requests.isEmpty)
    }

    @Test func topMarksThisPlayerAndMeReturnsTheirPlace() async throws {
        let t = FakeTransport()
        t.script = [FakeTransport.ok(page), FakeTransport.ok(page)]
        let p = try await boards(t).top("high-scores", limit: 2, offset: 0)
        #expect(p.board.minScore == 0 && p.board.maxScore == nil && p.board.best == "highest")
        #expect(p.top.map(\.name) == ["Bo", "Ada"])
        #expect(p.top.map(\.isYou) == [false, true])
        #expect(t.requests[0].path == "\(base)/high-scores?limit=2&offset=0")
        #expect(t.requests[0].auth != nil)
        #expect(try await boards(t).me("high-scores")?.rank == 2)
    }

    @Test func lookingNeedsNoPlayer() async throws {
        let t = FakeTransport()
        t.currentPlayer = nil
        t.script = [FakeTransport.ok(page), FakeTransport.ok(["leaderboards": .array([page["board"]!])])]
        _ = try await boards(t).top("high-scores")
        #expect(t.requests[0].auth == nil)
        #expect(try await boards(t).list().map(\.id) == ["high-scores"])
        #expect(try await boards(t).me("high-scores") == nil)
        #expect(try await boards(t).removeMine() == 0)
        #expect(t.requests.count == 2)
    }

    @Test func removeMineSendsThePlayer() async throws {
        let t = FakeTransport()
        t.script = [FakeTransport.ok(["removed": 3])]
        #expect(try await boards(t).removeMine() == 3)
        #expect(t.requests[0].method == "DELETE" && t.requests[0].path == "\(base)/player" && t.requests[0].auth != nil)
    }

    @Test func credentialsNeverTravelOverPlainHTTP() async throws {
        let t = FakeTransport(baseURL: URL(string: "http://api.example.test")!)
        await #expect { try await boards(t).submit("high-scores", score: 1) } throws: {
            ($0 as? Ludport.MultiplayerError)?.code == "INSECURE_CONNECTION"
        }
        #expect(t.requests.isEmpty)
    }
}
