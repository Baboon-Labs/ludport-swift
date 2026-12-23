import Foundation
import Testing
@testable import LudportKit

/// An in-process stand-in for the saved data HTTP API: tests script each answer, so retries, lost answers and the
/// code flow play out the same way on every run (the JavaScript SDK's tests stub `fetch` the same way).
@MainActor
final class FakeTransport: Ludport.IdentityTransport {
    let baseURL: URL
    let publicKey: String

    var issuedPlayer = Ludport.PlayerCredentials(id: "p_1", secret: String(repeating: "s", count: 43))
    var currentPlayer: Ludport.PlayerCredentials?
    var pendingValue: Ludport.PendingRedeem?
    var replaced: [Ludport.PlayerCredentials] = []

    /// Answers consumed in order, one per request.
    var script: [(status: Int, retryAfter: Double?, body: JSONValue?)] = []
    /// The next N requests throw a network error (a lost answer).
    var networkFailsRemaining = 0
    /// The next request hangs until its per-attempt timeout fires (a stalled connection).
    var timedOutOnce = false
    /// Called with the request number after each request is recorded (to change state between attempts).
    var onRequest: ((Int) -> Void)?

    private(set) var requests: [(method: String, path: String, op: String?, auth: String?, body: JSONValue?)] = []

    init(baseURL: URL = URL(string: "https://api.example.test")!, publicKey: String = "pk_test") {
        self.baseURL = baseURL
        self.publicKey = publicKey
        currentPlayer = issuedPlayer
    }

    /// Whether this transport pretends to have a player store (for the redemption persistence guard).
    var canPersist = true

    func player() async throws -> Ludport.PlayerCredentials {
        if let playerError { throw playerError }
        return issuedPlayer
    }
    func activePlayer() -> Ludport.PlayerCredentials? { currentPlayer }
    func knownPlayer() -> Ludport.PlayerCredentials? { currentPlayer }
    /// Thrown by player() instead of answering (registration refused).
    var playerError: Ludport.MultiplayerError?
    var canPersistCredentials: Bool { canPersist }
    func ready() async throws {}
    func current() -> Ludport.PlayerCredentials? { currentPlayer }

    @discardableResult
    func become(_ p: Ludport.PlayerCredentials) throws -> Ludport.PlayerCredentials? {
        let before = currentPlayer
        if let old = before, old.id != p.id { replaced.append(old) }
        currentPlayer = p
        issuedPlayer = p
        return before
    }

    func forget() { currentPlayer = nil }

    func pending() -> Ludport.PendingRedeem? { pendingValue }
    func setPending(_ pending: Ludport.PendingRedeem?) { pendingValue = pending }

    func fail(_ info: Ludport.DataErrorInfo) -> Ludport.MultiplayerError {
        Ludport.MultiplayerError(code: info.code, message: info.message, fix: info.fix, details: info.details)
    }

    func request(method: String, path: String, body: JSONValue?, op: String?, auth: String?, timeoutMs: Double) async throws
        -> (status: Int, retryAfter: Double?, body: JSONValue?) {
        requests.append((method, path, op, auth, body))
        onRequest?(requests.count)
        if timedOutOnce {
            timedOutOnce = false
            throw AttemptTimedOut()
        }
        if networkFailsRemaining > 0 {
            networkFailsRemaining -= 1
            throw URLError(.networkConnectionLost)
        }
        guard !script.isEmpty else {
            Issue.record("unscripted request \(method) \(path)")
            throw URLError(.networkConnectionLost)
        }
        let next = script.removeFirst()
        return (next.0, next.1, next.2)
    }

    // Convenience answer builders.

    static func saved(_ key: String, value: JSONValue, version: Int) -> JSONValue {
        .object(["key": .string(key), "value": value, "version": .number(Double(version)), "bytes": 11,
                 "updatedAt": "2026-12-21T00:00:00Z", "canUndo": true])
    }

    static func write(_ key: String, version: Int, undoKept: Bool? = nil) -> JSONValue {
        var o: JSONObject = ["key": .string(key), "version": .number(Double(version)), "bytes": 11,
                             "updatedAt": .string("2026-12-21T00:00:00Z")]
        if let undoKept { o["undoKept"] = .bool(undoKept) }
        return .object(o)
    }

    static func error(_ code: String, message: String = "m", fix: String = "f", details: JSONObject = [:]) -> JSONValue {
        .object(["error": .object(["code": .string(code), "message": .string(message), "fix": .string(fix),
                                   "details": .object(details)])])
    }

    static func ok(_ body: JSONValue) -> (status: Int, retryAfter: Double?, body: JSONValue?) { (200, nil, body) }
    static func http(_ status: Int, _ body: JSONValue, after: Double? = nil) -> (status: Int, retryAfter: Double?, body: JSONValue?) {
        (status, after, body)
    }
}

@MainActor
struct SavedDataTests {
    @Test func retriesALostAnswerWithTheSameOperationId() async throws {
        let t = FakeTransport()
        t.networkFailsRemaining = 1
        t.script = [FakeTransport.ok(FakeTransport.write("progress", version: 5))]
        let w = try await Ludport.PlayerData(transport: t).set("progress", value: ["level": 1], version: 0)
        #expect(w.version == 5)
        #expect(t.requests.count == 2)
        #expect(t.requests[0].op == t.requests[1].op)
        #expect(t.requests[0].op?.hasPrefix("op_") == true)
    }

    @Test func retriesAfterATimedOutAttemptWithTheSameOperationId() async throws {
        let t = FakeTransport()
        t.timedOutOnce = true
        t.script = [FakeTransport.ok(FakeTransport.write("progress", version: 5))]
        let w = try await Ludport.PlayerData(transport: t).set("progress", value: ["level": 1], version: 0)
        #expect(w.version == 5)
        #expect(t.requests.count == 2)
        #expect(t.requests[0].op == t.requests[1].op)
    }

    @Test func saysTheOutcomeIsUnknownWhenNoAttemptGetsAnAnswer() async throws {
        let t = FakeTransport()
        t.networkFailsRemaining = 10
        do {
            _ = try await Ludport.PlayerData(transport: t).set("progress", value: ["level": 1], version: 0)
            Issue.record("expected SAVED_DATA_UNREACHABLE")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "SAVED_DATA_UNREACHABLE")
        }
        #expect(t.requests.count == 5)
    }

    @Test func neverRetriesAVersionConflict() async throws {
        let t = FakeTransport()
        t.script = [FakeTransport.http(409, FakeTransport.error("SAVED_DATA_VERSION_CONFLICT", details: ["currentVersion": 9]))]
        do {
            _ = try await Ludport.PlayerData(transport: t).set("progress", value: ["level": 1], version: 3)
            Issue.record("expected SAVED_DATA_VERSION_CONFLICT")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "SAVED_DATA_VERSION_CONFLICT")
            #expect(e.details?["currentVersion"]?.intValue == 9)
        }
        #expect(t.requests.count == 1)
    }

    @Test func getReturnsNilWhenThereIsNoSave() async throws {
        let t = FakeTransport()
        t.script = [FakeTransport.http(404, FakeTransport.error("SAVED_DATA_NOT_FOUND"))]
        let v = try await Ludport.PlayerData(transport: t).get("progress")
        #expect(v == nil)
        #expect(t.requests.count == 1)
    }

    @Test func retriesBusyThenSucceeds() async throws {
        let t = FakeTransport()
        t.script = [
            FakeTransport.http(503, FakeTransport.error("SAVED_DATA_BUSY"), after: 1),
            FakeTransport.ok(FakeTransport.write("progress", version: 2)),
        ]
        let w = try await Ludport.PlayerData(transport: t).set("progress", value: ["level": 1], version: 0)
        #expect(w.version == 2)
        #expect(t.requests.count == 2)
    }

    @Test func updateReadsAgainAfterAConflictAndReapplies() async throws {
        let t = FakeTransport()
        t.script = [
            FakeTransport.ok(FakeTransport.saved("progress", value: ["level": .number(1)], version: 5)),
            FakeTransport.http(409, FakeTransport.error("SAVED_DATA_VERSION_CONFLICT", details: ["currentVersion": 6])),
            FakeTransport.ok(FakeTransport.saved("progress", value: ["level": .number(2)], version: 6)),
            FakeTransport.ok(FakeTransport.write("progress", version: 7)),
        ]
        var seen: [Int] = []
        let v = try await Ludport.PlayerData(transport: t).update("progress") { current in
            let level = current?["level"]?.intValue ?? 0
            seen.append(level)
            return ["level": .number(Double(level + 1))]
        }
        #expect(seen == [1, 2])
        #expect(v.value["level"]?.intValue == 3)
        #expect(v.version == 7)
        #expect(v.canUndo)
        #expect(t.requests.count == 4)
    }

    @Test func gameDataReadsWithoutPlayerAuth() async throws {
        let t = FakeTransport()
        t.script = [FakeTransport.ok(FakeTransport.saved("config", value: ["season": .number(3)], version: 1))]
        let v = try await Ludport.GameData(transport: t).get("config")
        #expect(v?.value["season"]?.intValue == 3)
        #expect(t.requests.count == 1)
        #expect(t.requests[0].auth == nil)
    }

    @Test func authenticatedCallsNeedHttpsApartFromLocalhost() async throws {
        let remote = FakeTransport(baseURL: URL(string: "http://api.example.test")!)
        do {
            _ = try await Ludport.PlayerData(transport: remote).get("progress")
            Issue.record("expected INSECURE_CONNECTION")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "INSECURE_CONNECTION")
        }
        #expect(remote.requests.isEmpty)
        // Public game configuration carries no credentials: plain http stays allowed for it.
        remote.script = [FakeTransport.ok(FakeTransport.saved("config", value: ["season": .number(3)], version: 1))]
        #expect(try await Ludport.GameData(transport: remote).get("config")?.value["season"]?.intValue == 3)
    }

    @Test func retriesKeepTheSamePlayerEvenIfTheIdentityChanges() async throws {
        let t = FakeTransport()
        let first = t.issuedPlayer
        let other = Ludport.PlayerCredentials(id: "p_other", secret: String(repeating: "z", count: 43))
        t.networkFailsRemaining = 1
        t.script = [FakeTransport.ok(FakeTransport.write("progress", version: 5))]
        t.onRequest = { n in if n == 1 { t.issuedPlayer = other; t.currentPlayer = other } }
        _ = try await Ludport.PlayerData(transport: t).set("progress", value: ["level": 1], version: 0)
        #expect(t.requests.count == 2)
        #expect(t.requests[0].auth == "Player \(first.id):\(first.secret)")
        #expect(t.requests[1].auth == "Player \(first.id):\(first.secret)")
    }

    @Test func updateAbortsWhenThePlayerChangesBeforeTheWrite() async throws {
        let t = FakeTransport()
        let expected = t.issuedPlayer
        t.script = [FakeTransport.ok(FakeTransport.saved("progress", value: ["level": .number(1)], version: 5))]
        let other = Ludport.PlayerCredentials(id: "p_other", secret: String(repeating: "z", count: 43))
        do {
            _ = try await Ludport.PlayerData(transport: t).update("progress") { _ in
                // The device is redeemed (or its player revoked) while change() runs.
                t.issuedPlayer = other
                t.currentPlayer = other
                return ["level": .number(2)]
            }
            Issue.record("expected PLAYER_CHANGED")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "PLAYER_CHANGED")
        }
        // Only the read went out, and it ran as the player the operation started with; no write was sent.
        #expect(t.requests.count == 1)
        #expect(t.requests[0].method == "GET")
        #expect(t.requests[0].auth == "Player \(expected.id):\(expected.secret)")
    }

    @Test func updateKeepsTheStartingPlayerAcrossConflictRetries() async throws {
        let t = FakeTransport()
        let expected = t.issuedPlayer
        let other = Ludport.PlayerCredentials(id: "p_other", secret: String(repeating: "z", count: 43))
        t.script = [
            FakeTransport.ok(FakeTransport.saved("progress", value: ["level": .number(1)], version: 5)),
            FakeTransport.http(409, FakeTransport.error("SAVED_DATA_VERSION_CONFLICT", details: ["currentVersion": 6])),
            FakeTransport.ok(FakeTransport.saved("progress", value: ["level": .number(2)], version: 6)),
            FakeTransport.ok(FakeTransport.write("progress", version: 7)),
        ]
        // After the conflict, player() would resolve a different player; activePlayer stays the same.
        t.onRequest = { n in if n == 2 { t.issuedPlayer = other } }
        let v = try await Ludport.PlayerData(transport: t).update("progress") { current in
            ["level": .number(Double((current?["level"]?.intValue ?? 0) + 1))]
        }
        #expect(v.value["level"]?.intValue == 3)
        #expect(t.requests.count == 4)
        for r in t.requests {
            #expect(r.auth == "Player \(expected.id):\(expected.secret)")
        }
    }

    @Test func updateReportsNoUndoWhenCentralKeptNoCopy() async throws {
        let t = FakeTransport()
        t.script = [
            FakeTransport.ok(FakeTransport.saved("progress", value: ["level": .number(1)], version: 5)),
            FakeTransport.ok(FakeTransport.write("progress", version: 6, undoKept: false)),
        ]
        let v = try await Ludport.PlayerData(transport: t).update("progress") { _ in ["level": .number(2)] }
        #expect(v.canUndo == false) // a previous value existed, but central had no room to keep it for undo

        let t2 = FakeTransport()
        t2.script = [
            FakeTransport.ok(FakeTransport.saved("progress", value: ["level": .number(1)], version: 5)),
            FakeTransport.ok(FakeTransport.write("progress", version: 6, undoKept: true)),
        ]
        #expect(try await Ludport.PlayerData(transport: t2).update("progress") { _ in ["level": .number(2)] }.canUndo == true)
    }

    /// Needs a Keychain: a bare test bundle in the iOS simulator has none (error -34018), so it runs on request only.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LUDPORT_TEST_KEYCHAIN"] == "1"))
    func keychainStoreReadsBackWhatItStored() throws {
        let store = Ludport.KeychainPlayerStore(service: "com.ludport.player.tests.stored")
        let c = Ludport.PlayerCredentials(id: "p_kc", secret: "s_kc")
        defer { store.delete(publicKey: "pk_kc") }
        store.delete(publicKey: "pk_kc")
        #expect(try store.read(publicKey: "pk_kc") == nil)
        try store.store(c, publicKey: "pk_kc")
        #expect(try store.read(publicKey: "pk_kc") == c)
    }

    @Test func deleteAllIsNotRetriedAfterALostAnswer() async throws {
        let t = FakeTransport()
        t.networkFailsRemaining = 1
        do {
            _ = try await Ludport.PlayerData(transport: t).deleteAll()
            Issue.record("expected SAVED_DATA_UNREACHABLE")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "SAVED_DATA_UNREACHABLE")
        }
        #expect(t.requests.count == 1)
    }
}

@MainActor
struct IdentityTests {
    @Test func redeemKeepsOneRequestIdAndCompletesRecovery() async throws {
        let t = FakeTransport()
        let newPlayer = Ludport.PlayerCredentials(id: "p_2", secret: String(repeating: "t", count: 43))
        t.script = [
            FakeTransport.ok(.object(["kind": .string("recovery"), "player": .object(["id": .string("p_2"), "secret": .string(newPlayer.secret)]), "completeRequired": .bool(true)])),
            FakeTransport.ok(.object(["completed": .bool(true), "recoveryCode": .string("recovery-next")])),
        ]
        let r = try await Ludport.Identity(transport: t).redeem("ABCD-EFGH")
        #expect(r.kind == "recovery")
        #expect(r.recoveryCode == "recovery-next")
        #expect(t.currentPlayer == newPlayer)
        #expect(t.pendingValue == nil)
        // The same request id flows from redeem to complete (in the bodies).
        #expect(t.requests.count == 2)
        let first = t.requests[0].body?["requestId"]?.stringValue
        let second = t.requests[1].body?["requestId"]?.stringValue
        #expect(first == second)
        #expect(first?.hasPrefix("r_") == true)
    }

    @Test func redeemRetriesAfterATimedOutAttemptWithTheSameRequestId() async throws {
        let t = FakeTransport()
        t.timedOutOnce = true
        t.script = [FakeTransport.ok(.object(["kind": .string("move"), "player": .object(["id": .string("p_2"), "secret": .string(String(repeating: "t", count: 43))])]))]
        let r = try await Ludport.Identity(transport: t).redeem("ABCD-EFGH")
        #expect(r.kind == "move")
        #expect(t.requests.count == 2)
        #expect(t.requests[0].body?["requestId"]?.stringValue == t.requests[1].body?["requestId"]?.stringValue)
    }

    @Test func confirmRetriesKeepTheSamePlayerEvenIfTheIdentityChanges() async throws {
        let t = FakeTransport()
        let first = t.issuedPlayer
        let other = Ludport.PlayerCredentials(id: "p_other", secret: String(repeating: "z", count: 43))
        t.networkFailsRemaining = 1
        t.script = [FakeTransport.ok(.object(["confirmed": .bool(true)]))]
        t.onRequest = { n in if n == 1 { t.issuedPlayer = other } }
        try await Ludport.Identity(transport: t).confirmRecoveryCode("code-1")
        #expect(t.requests.count == 2)
        #expect(t.requests[0].auth == "Player \(first.id):\(first.secret)")
        #expect(t.requests[1].auth == "Player \(first.id):\(first.secret)")
    }

    @Test func redeemRefusesWithoutAPlayerStore() async throws {
        let t = FakeTransport()
        t.canPersist = false
        do {
            _ = try await Ludport.Identity(transport: t).redeem("ABCD-EFGH")
            Issue.record("expected PLAYER_STORAGE_REQUIRED")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "PLAYER_STORAGE_REQUIRED")
        }
        #expect(t.requests.isEmpty)
    }

    @Test func errorAnswersAreNotRetried() async throws {
        let t = FakeTransport()
        t.script = [FakeTransport.http(400, FakeTransport.error("PLAYER_CODE_INVALID"))]
        do {
            _ = try await Ludport.Identity(transport: t).redeem("ABCD-EFGH")
            Issue.record("expected PLAYER_CODE_INVALID")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "PLAYER_CODE_INVALID")
        }
        #expect(t.requests.count == 1)
    }

    @Test func resumeFinishesARecoveryThatStoppedHalfway() async throws {
        let t = FakeTransport()
        t.pendingValue = Ludport.PendingRedeem(requestId: "r_abcdef0123456789abcdef01", saved: true)
        t.script = [FakeTransport.ok(.object(["completed": .bool(true), "recoveryCode": .string("recovery-fresh")]))]
        let code = try await Ludport.Identity(transport: t).resume()
        #expect(code == "recovery-fresh")
        #expect(t.pendingValue == nil)
    }

    @Test func resumeIsNilWhenNothingIsPending() async throws {
        let t = FakeTransport()
        let code = try await Ludport.Identity(transport: t).resume()
        #expect(code == nil)
        #expect(t.requests.isEmpty)
    }

    @Test func refusesPlainHttpExceptLocalhost() async throws {
        let remote = FakeTransport(baseURL: URL(string: "http://api.example.test")!)
        do {
            _ = try await Ludport.Identity(transport: remote).moveCode()
            Issue.record("expected INSECURE_CONNECTION")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "INSECURE_CONNECTION")
        }
        #expect(remote.requests.isEmpty)

        let local = FakeTransport(baseURL: URL(string: "http://localhost:8787")!)
        local.script = [FakeTransport.ok(.object(["code": .string("ABCD-EFGH"), "expiresAt": .string("2026-12-21T00:15:00Z")]))]
        let c = try await Ludport.Identity(transport: local).moveCode()
        #expect(c.code == "ABCD-EFGH")
    }

    @Test func revokingThisDeviceForgetsThePlayer() async throws {
        let t = FakeTransport()
        t.script = [FakeTransport.ok(.object(["removed": .string("d1"), "current": .bool(true)]))]
        try await Ludport.Identity(transport: t).revokeDevice("d1")
        #expect(t.currentPlayer == nil)
    }

    @Test func redeemingAMoveCodeKeepsThePreviousPlayer() async throws {
        let t = FakeTransport()
        let old = t.issuedPlayer
        let next = Ludport.PlayerCredentials(id: "p_9", secret: String(repeating: "u", count: 43))
        t.script = [FakeTransport.ok(.object(["kind": .string("move"), "player": .object(["id": .string("p_9"), "secret": .string(next.secret)])]))]
        let r = try await Ludport.Identity(transport: t).redeem("ABCD-EFGH")
        #expect(r.previous == old)
        #expect(t.replaced == [old])
        #expect(t.currentPlayer == next)
    }
}
