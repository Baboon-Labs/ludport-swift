import Foundation
import Testing
@testable import LudportKit

/// Saved data against a real local Ludport stack (docs: the setup harness in tests/native-devices/saved-data).
/// Runs only when both variables are set:
///
///     LUDPORT_TEST_BASE_URL=http://localhost:<port> LUDPORT_TEST_SAVED_PUBLIC_KEY=pk_... swift test --filter SavedDataIntegrationTests
///
/// The harness opens saved data platform-wide, makes one game with saved data on and seeds its `season`
/// configuration. Every player here registers with `test: true` and stays out of the game's metrics.
private let savedDataBaseURL = ProcessInfo.processInfo.environment["LUDPORT_TEST_BASE_URL"].flatMap(URL.init(string:))
private let savedDataPublicKey = ProcessInfo.processInfo.environment["LUDPORT_TEST_SAVED_PUBLIC_KEY"] ?? ProcessInfo.processInfo.environment["LUDPORT_TEST_PUBLIC_KEY"]

/// A pending-redeem store in memory, so test runs never leave state in UserDefaults.
final class PendingMemoryStore: Ludport.PendingRedeemStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Ludport.PendingRedeem] = [:]
    func load(publicKey: String) -> Ludport.PendingRedeem? {
        lock.lock(); defer { lock.unlock() }
        return items[publicKey]
    }

    func save(_ pending: Ludport.PendingRedeem?, publicKey: String) {
        lock.lock(); defer { lock.unlock() }
        items[publicKey] = pending
    }
}

@MainActor
@Suite(.enabled(if: savedDataBaseURL != nil && savedDataPublicKey != nil), .serialized)
struct SavedDataIntegrationTests {
    static let baseURL = savedDataBaseURL
    static let publicKey = savedDataPublicKey

    func client(_ name: String, store: Ludport.PlayerStore = Ludport.MemoryPlayerStore(), key: String = SavedDataIntegrationTests.publicKey!) -> Ludport.Client {
        Ludport.Client(publicKey: key, baseURL: SavedDataIntegrationTests.baseURL!, name: name, test: true, playerStore: store, pendingStore: PendingMemoryStore())
    }

    @Test func savesLoadAndSurviveARestart() async throws {
        let store = Ludport.MemoryPlayerStore()
        let first = client("swift-saves-a", store: store)
        let wrote = try await first.data.player.update("progress") { _ in ["level": 2, "coins": 30] }
        #expect(wrote.value["level"]?.intValue == 2)
        let id = first.player?.id

        // A new client with the same store is the same player with the same progress.
        let again = client("swift-saves-b", store: store)
        let loaded = try await again.data.player.get("progress")
        #expect(again.player?.id == id)
        #expect(loaded?.value["coins"]?.intValue == 30)
        #expect(loaded?.version == wrote.version)
    }

    /// The harness creates `high-scores` (highest wins). Scores from earlier runs may be on it, so only this player's own
    /// place is exact.
    @Test func leaderboardKeepsTheBestAndFollowsAMovedPlayer() async throws {
        let c = client("swift-board")
        #expect(try await c.leaderboards.list().contains { $0.id == "high-scores" && $0.best == "highest" })
        #expect(try await c.leaderboards.me("high-scores") == nil)
        let first = try await c.leaderboards.submit("high-scores", score: 500, name: "Swift A")
        #expect(first.improved && first.you.score == 500 && first.you.name == "Swift A")
        let worse = try await c.leaderboards.submit("high-scores", score: 20)
        #expect(!worse.improved && worse.you.score == 500)

        // The same player on a second device has the same place, and a better score there counts for both.
        let code = try await c.identity.moveCode()
        let phone = client("swift-board-2")
        _ = try await phone.identity.redeem(code.code)
        #expect(try await phone.leaderboards.me("high-scores")?.score == 500)
        _ = try await phone.leaderboards.submit("high-scores", score: 900)
        #expect(try await c.leaderboards.me("high-scores")?.score == 900)

        #expect(try await c.leaderboards.removeMine() == 1)
        #expect(try await phone.leaderboards.me("high-scores") == nil)
        do {
            _ = try await c.leaderboards.top("no-such-board")
            Issue.record("expected LEADERBOARD_NOT_FOUND")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "LEADERBOARD_NOT_FOUND")
        }
    }

    @Test func firstTimePlayerGetsNilThenSaves() async throws {
        let c = client("swift-first")
        #expect(try await c.data.player.get("settings") == nil)
        let w = try await c.data.player.set("settings", value: ["music": false], version: 0)
        #expect(w.version > 0)
        #expect(try await c.data.player.get("settings")?.value["music"]?.boolValue == false)
    }

    @Test func versionConflictIsDetectedAndUpdateResolves() async throws {
        let c = client("swift-conflict")
        let first = try await c.data.player.set("score", value: ["n": 1], version: 0)
        do {
            _ = try await c.data.player.set("score", value: ["n": 2], version: 0)
            Issue.record("expected SAVED_DATA_VERSION_CONFLICT")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "SAVED_DATA_VERSION_CONFLICT")
            #expect(e.details?["currentVersion"]?.intValue == first.version)
        }
        // update() reads first, so it lands on the newest version.
        let v = try await c.data.player.update("score") { current in
            ["n": .number(Double((current?["n"]?.intValue ?? 0) + 5))]
        }
        #expect(v.value["n"]?.intValue == 6)
    }

    @Test func undoDeleteAndDeleteAll() async throws {
        let c = client("swift-cleanup")
        let first = try await c.data.player.set("toy", value: ["n": 1], version: 0)
        let second = try await c.data.player.set("toy", value: ["n": 2], version: first.version)
        let undone = try await c.data.player.undo("toy", version: second.version)
        #expect(undone.version > second.version)
        #expect(try await c.data.player.get("toy")?.value["n"]?.intValue == 1)
        let gone = try await c.data.player.delete("toy", version: undone.version)
        #expect(gone)
        #expect(try await c.data.player.delete("toy", version: undone.version) == false)

        let kept = try await c.data.player.set("keep", value: ["a": 1], version: 0)
        #expect(kept.version > 0)
        let all = try await c.data.player.deleteAll()
        #expect(all >= 1)
        #expect(try await c.data.player.list().isEmpty)
    }

    @Test func gameConfigurationIsReadableByEveryPlayer() async throws {
        let c = client("swift-config")
        let season = try await c.data.game.get("season")
        #expect(season?.value["number"]?.intValue == 3)
        let all = try await c.data.game.list()
        #expect(all.contains { $0.key == "season" })
    }

    @Test func wrongCredentialsNeverReplaceThePlayer() async throws {
        let store = Ludport.MemoryPlayerStore()
        let wrong = Ludport.PlayerCredentials(id: "p_" + String(repeating: "0", count: 24), secret: String(repeating: "y", count: 43))
        store.save(wrong, publicKey: SavedDataIntegrationTests.publicKey!)
        let c = client("swift-wrong", store: store)
        c.replacePlayer = false
        do {
            _ = try await c.data.player.get("progress")
            Issue.record("expected PLAYER_AUTH_FAILED")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "PLAYER_AUTH_FAILED")
        }
        #expect(c.player == wrong)
        #expect(c.replacedPlayers.isEmpty)
    }

    @Test func moveCodeTakesThePlayerToAnotherDevice() async throws {
        let a = client("swift-move-a")
        _ = try await a.data.player.update("progress") { _ in ["level": 4] }
        let code = try await a.identity.moveCode()
        #expect(code.code.count == 9) // ABCD-EFGH

        let b = client("swift-move-b")
        let redeemed = try await b.identity.redeem(code.code, label: "iPhone")
        #expect(redeemed.kind == "move")
        #expect(b.player?.id == a.player?.id)
        #expect(try await b.data.player.get("progress")?.value["level"]?.intValue == 4)
    }

    @Test func usedMoveCodeIsRefusedOnAnotherDevice() async throws {
        let a = client("swift-used-a")
        let code = try await a.identity.moveCode()
        _ = try await client("swift-used-b").identity.redeem(code.code)

        let c = client("swift-used-c")
        do {
            _ = try await c.identity.redeem(code.code)
            Issue.record("expected PLAYER_CODE_INVALID")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "PLAYER_CODE_INVALID", "got \(e.code): \(e.message)")
        }
        #expect(c.player == nil || c.player?.id != a.player?.id)
    }

    @Test func recoveryCodeFlow() async throws {
        let a = client("swift-recovery-a")
        _ = try await a.data.player.update("progress") { _ in ["level": 7] }

        let recovery = try await a.identity.recoveryCode()
        #expect(recovery.count >= 12)
        try await a.identity.confirmRecoveryCode(recovery)
        let devices = try await a.identity.devices()
        #expect(devices.hasRecoveryCode)

        // A fresh device redeems the recovery code: it becomes the player and gets the next code to keep safe.
        let b = client("swift-recovery-b")
        let redeemed = try await b.identity.redeem(recovery, label: "New phone")
        #expect(redeemed.kind == "recovery")
        #expect(redeemed.recoveryCode != nil && redeemed.recoveryCode != recovery)
        #expect(b.player?.id == a.player?.id)
        #expect(try await b.data.player.get("progress")?.value["level"]?.intValue == 7)
    }

    @Test func deviceRevocationStopsTheOtherDevice() async throws {
        let a = client("swift-revoke-a")
        _ = try await a.data.player.set("progress", value: ["level": 1], version: 0)
        let code = try await a.identity.moveCode()
        let b = client("swift-revoke-b")
        _ = try await b.identity.redeem(code.code)

        // A removes the other device; that device's next call is refused and its player stays as it was.
        let list = try await a.identity.devices()
        let other = try #require(list.devices.first { !$0.current })
        try await a.identity.revokeDevice(other.id)

        do {
            _ = try await b.data.player.get("progress")
            Issue.record("expected PLAYER_AUTH_FAILED")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "PLAYER_AUTH_FAILED")
        }
        // The revoking device keeps working.
        #expect(try await a.data.player.get("progress")?.value["level"]?.intValue == 1)
    }

    @Test func resumeAtStartIsSafeWhenNothingIsPending() async throws {
        let c = client("swift-resume")
        #expect(try await c.identity.resume() == nil)
    }
}
