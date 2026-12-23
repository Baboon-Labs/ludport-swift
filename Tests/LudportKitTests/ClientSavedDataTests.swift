import Foundation
import Testing
@testable import LudportKit

/// Answers any request from a closure, recording method, path, headers and body. `nil` drops the request (a lost
/// network answer). Like JoinStub in PlayerReplacementTests: no Ludport stack needed.
final class ApiStub: URLProtocol, @unchecked Sendable {
    struct Recorded {
        let method: String
        let path: String
        let auth: String?
        let op: String?
        let body: String?
    }

    nonisolated(unsafe) static var reply: ((Recorded) -> (Int, String)?)?
    nonisolated(unsafe) static var requests: [Recorded] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open()
            var collected = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                collected.append(buffer, count: n)
            }
            stream.close()
            data = collected
        }
        let url = request.url
        let path = (url?.path ?? "") + (url?.query.map { "?\($0)" } ?? "")
        let rec = Recorded(
            method: request.httpMethod ?? "",
            path: path,
            auth: request.value(forHTTPHeaderField: "authorization"),
            op: request.value(forHTTPHeaderField: "idempotency-key"),
            body: data.flatMap { String(data: $0, encoding: .utf8) }
        )
        Self.requests.append(rec)
        guard let (status, text) = Self.reply?(rec) else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func session(_ handler: @escaping (Recorded) -> (Int, String)?) -> URLSession {
        Self.reply = handler
        Self.requests = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ApiStub.self]
        return URLSession(configuration: config)
    }

    static func bodyJSON(_ body: String?) -> [String: Any] {
        guard let body, let data = body.data(using: .utf8) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}

/// A player store that can fail on demand, to cover storage failures (locked Keychain, full disk, damaged item).
final class ControllableStore: Ludport.PlayerStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Ludport.PlayerCredentials] = [:]
    var readError: Ludport.PlayerStoreError?
    var writeError: Ludport.PlayerStoreError?
    private(set) var writes = 0

    func seed(_ credentials: Ludport.PlayerCredentials, key: String = "pk_test") {
        lock.lock(); defer { lock.unlock() }
        items[key] = credentials
    }

    func stored(_ key: String = "pk_test") -> Ludport.PlayerCredentials? {
        lock.lock(); defer { lock.unlock() }
        return items[key]
    }

    func load(publicKey: String) -> Ludport.PlayerCredentials? { try? read(publicKey: publicKey) }

    func save(_ credentials: Ludport.PlayerCredentials, publicKey: String) { try? store(credentials, publicKey: publicKey) }

    func delete(publicKey: String) {
        lock.lock(); defer { lock.unlock() }
        items.removeValue(forKey: publicKey)
    }

    func read(publicKey: String) throws -> Ludport.PlayerCredentials? {
        if let e = readError { throw e }
        return stored(publicKey)
    }

    func store(_ credentials: Ludport.PlayerCredentials, publicKey: String) throws {
        if let e = writeError { throw e }
        lock.lock(); defer { lock.unlock() }
        writes += 1
        items[publicKey] = credentials
    }
}

/// Client-level regressions for identity and credential handling with a real Client and a scripted transport.
@MainActor @Suite(.serialized) struct ClientSavedDataTests {
    let old = Ludport.PlayerCredentials(id: "p_old", secret: "s_old")
    let new = Ludport.PlayerCredentials(id: "p_new", secret: "s_new")

    func client(store: Ludport.PlayerStore, session: URLSession, base: String = "https://api.test", pending: Ludport.PendingRedeemStore = PendingMemoryStore()) -> Ludport.Client {
        Ludport.Client(publicKey: "pk_test", baseURL: URL(string: base)!, test: true, playerStore: store, pendingStore: pending, session: session)
    }

    @Test func storageReadFailureNeverCreatesANewPlayer() async throws {
        let store = ControllableStore()
        let session = ApiStub.session { rec in
            if rec.path == "/v1/players" { return (201, #"{"player":{"id":"p_reg","secret":"s_reg"}}"#) }
            if rec.path.hasSuffix("/player/x") { return (404, #"{"error":{"code":"SAVED_DATA_NOT_FOUND","message":"m","fix":"f"}}"#) }
            return nil
        }
        let c = client(store: store, session: session)

        store.readError = Ludport.PlayerStoreError(kind: .unavailable, detail: "OSStatus -25308")
        do {
            _ = try await c.data.player.get("x")
            Issue.record("expected PLAYER_STORAGE_UNAVAILABLE")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "PLAYER_STORAGE_UNAVAILABLE")
        }
        #expect(ApiStub.requests.isEmpty) // no registration, no data call
        #expect(c.player == nil)

        store.readError = Ludport.PlayerStoreError(kind: .unreadable, detail: "bad json")
        do {
            _ = try await c.data.player.get("x")
            Issue.record("expected PLAYER_STORAGE_UNREADABLE")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "PLAYER_STORAGE_UNREADABLE")
        }
        #expect(ApiStub.requests.isEmpty)

        // A store that works again and has no player (definitely missing) registers one, as a first-time player should.
        store.readError = nil
        #expect(try await c.data.player.get("x") == nil)
        #expect(ApiStub.requests.map(\.path) == ["/v1/players", "/v1/data/pk_test/player/x"])
        #expect(c.player?.id == "p_reg")
        #expect(store.stored()?.id == "p_reg")
    }

    @Test func recoveryIsNotCompletedUntilCredentialsAreSaved() async throws {
        let store = ControllableStore()
        store.seed(old)
        let pending = PendingMemoryStore()
        let session = ApiStub.session { rec in
            if rec.path.hasSuffix("/identity/redeem") {
                return (200, #"{"kind":"recovery","player":{"id":"p_new","secret":"s_new"},"recoveryCode":"next-1","completeRequired":true}"#)
            }
            if rec.path.hasSuffix("/identity/redeem/complete") {
                return (200, #"{"completed":true,"recoveryCode":"next-2"}"#)
            }
            return nil
        }
        let c = client(store: store, session: session, pending: pending)

        store.writeError = Ludport.PlayerStoreError(kind: .unavailable, detail: "disk full")
        do {
            _ = try await c.identity.redeem("ABCD-EFGH")
            Issue.record("expected PLAYER_CREDENTIALS_NOT_SAVED")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "PLAYER_CREDENTIALS_NOT_SAVED")
        }
        // Not completed, old identity kept everywhere, pending redemption kept so the same attempt can resume.
        #expect(ApiStub.requests.filter { $0.path.hasSuffix("/identity/redeem/complete") }.isEmpty)
        #expect(c.player == old)
        #expect(store.stored() == old)
        #expect(c.replacedPlayers.isEmpty)
        let keptPending = pending.load(publicKey: "pk_test")
        #expect(keptPending != nil)
        #expect(keptPending?.saved != true)

        // Storage recovers: typing the code again resumes the same redemption and completes it.
        store.writeError = nil
        let r = try await c.identity.redeem("ABCD-EFGH")
        #expect(r.kind == "recovery")
        #expect(r.recoveryCode == "next-2")
        #expect(c.player == new)
        #expect(store.stored() == new)
        #expect(store.stored("pk_test.replaced") == old)
        #expect(pending.load(publicKey: "pk_test") == nil)
        #expect(ApiStub.requests.filter { $0.path.hasSuffix("/identity/redeem/complete") }.count == 1)
        let requestIds = ApiStub.requests
            .filter { $0.path.hasSuffix("/identity/redeem") }
            .map { ApiStub.bodyJSON($0.body)["requestId"] as? String ?? "" }
        #expect(requestIds.count == 2)
        #expect(Set(requestIds).count == 1) // same requestId: the server replays, the code is not used twice
    }

    @Test func interruptedRecoveryResumesAfterRestart() async throws {
        let store = ControllableStore()
        store.seed(new)
        let pending = PendingMemoryStore()
        pending.save(Ludport.PendingRedeem(requestId: "r_abcdef0123456789abcdef01", saved: true), publicKey: "pk_test")
        let session = ApiStub.session { rec in
            if rec.path.hasSuffix("/identity/redeem/complete") {
                return (200, #"{"completed":true,"recoveryCode":"fresh-code"}"#)
            }
            return nil
        }
        let c = client(store: store, session: session, pending: pending)
        let code = try await c.identity.resume()
        #expect(code == "fresh-code")
        #expect(pending.load(publicKey: "pk_test") == nil)
        #expect(ApiStub.requests.count == 1)
        #expect(ApiStub.requests[0].auth == "Player p_new:s_new")
    }

    @Test func authenticatedCallsAndRegistrationNeedHttpsApartFromLocalhost() async throws {
        let session = ApiStub.session { rec in
            if rec.path == "/v1/players" { return (201, #"{"player":{"id":"p_reg","secret":"s_reg"}}"#) }
            if rec.path.hasSuffix("/game/season") { return (404, #"{"error":{"code":"SAVED_DATA_NOT_FOUND","message":"m","fix":"f"}}"#) }
            if rec.path.hasSuffix("/player/x") { return (200, #"{"key":"x","value":{"n":1},"version":2,"bytes":3,"updatedAt":"t","canUndo":false}"#) }
            return nil
        }
        let remote = client(store: ControllableStore(), session: session, base: "http://api.example.test")
        do {
            _ = try await remote.data.player.get("x")
            Issue.record("expected INSECURE_CONNECTION")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "INSECURE_CONNECTION")
        }
        #expect(ApiStub.requests.isEmpty) // neither registration nor the authenticated data call was sent
        // Public game configuration carries no credentials: plain http is allowed for it.
        #expect(try await remote.data.game.get("season") == nil)
        #expect(ApiStub.requests.map(\.path) == ["/v1/data/pk_test/game/season"])
        // Localhost plain http still works for local test stacks.
        let local = client(store: ControllableStore(), session: session, base: "http://localhost:8787")
        #expect(try await local.data.player.get("x")?.version == 2)
        #expect(ApiStub.requests.contains { $0.path == "/v1/players" })
    }

    @Test func joinPersistFailureKeepsTheSavedIdentity() async throws {
        let store = ControllableStore()
        store.seed(old)
        let refused = #"{"error":{"code":"PLAYER_AUTH_FAILED","message":"m","fix":"f"}}"#
        let ok = #"{"token":"t1","wsUrl":"wss://node.test/v1/ws","room":"R","player":{"id":"p_new","secret":"s_new"}}"#
        var calls = 0
        let session = ApiStub.session { rec in
            if rec.path == "/v1/join" {
                calls += 1
                return calls == 1 ? (401, refused) : (200, ok)
            }
            return nil
        }
        let c = client(store: store, session: session)
        store.writeError = Ludport.PlayerStoreError(kind: .unavailable, detail: "disk full")
        do {
            _ = try await c.requestTicket(room: nil)
            Issue.record("expected PLAYER_CREDENTIALS_NOT_SAVED")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "PLAYER_CREDENTIALS_NOT_SAVED")
        }
        #expect(c.player == old)
        #expect(store.stored() == old)
        #expect(c.replacedPlayers.isEmpty)
    }

    @Test func joinRefusesPlainHttpApartFromLocalhost() async throws {
        let session = ApiStub.session { _ in
            (200, #"{"token":"t1","wsUrl":"wss://node.test/v1/ws","room":"R","player":{"id":"p_new","secret":"s_new"}}"#)
        }
        let remote = client(store: ControllableStore(), session: session, base: "http://api.example.test")
        do {
            _ = try await remote.requestTicket(room: nil)
            Issue.record("expected INSECURE_CONNECTION")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "INSECURE_CONNECTION")
        }
        #expect(ApiStub.requests.isEmpty) // the join never left the device: no credentials transmitted
        // localhost plain http still works for local test stacks.
        let local = client(store: ControllableStore(), session: session, base: "http://localhost:8787")
        _ = try await local.requestTicket(room: nil)
        #expect(ApiStub.requests.count == 1)
    }

    @Test func developerManagedCredentialsRefuseRedemption() async throws {
        let session = ApiStub.session { _ in
            (200, #"{"kind":"recovery","player":{"id":"p_new","secret":"s_new"},"recoveryCode":"next-1","completeRequired":true}"#)
        }
        // player: given and no store: the SDK keeps nothing, so it must refuse rather than complete an unpersisted recovery.
        let c = Ludport.Client(publicKey: "pk_test", baseURL: URL(string: "https://api.test")!, test: true,
                               player: old, playerStore: nil, pendingStore: nil, session: session)
        do {
            _ = try await c.identity.redeem("ABCD-EFGH")
            Issue.record("expected PLAYER_STORAGE_REQUIRED")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "PLAYER_STORAGE_REQUIRED")
        }
        #expect(ApiStub.requests.isEmpty)
        #expect(c.player == old)
    }

    @Test func deleteAllIsNotRetriedAfterALostAnswer() async throws {
        let store = ControllableStore()
        store.seed(old)
        let session = ApiStub.session { _ in nil } // the connection drops: the answer is lost
        let c = client(store: store, session: session)
        do {
            _ = try await c.data.player.deleteAll()
            Issue.record("expected SAVED_DATA_UNREACHABLE")
        } catch let e as Ludport.MultiplayerError {
            #expect(e.code == "SAVED_DATA_UNREACHABLE")
        }
        #expect(ApiStub.requests.count == 1)
        #expect(ApiStub.requests[0].method == "DELETE")
    }
}
