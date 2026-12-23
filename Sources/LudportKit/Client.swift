import Foundation

/// Ludport multiplayer for Swift apps (iOS, iPadOS, macOS, visionOS). See README.md.
///
/// ```swift
/// let client = Ludport.Client(publicKey: "pk_...", name: "Ada")
/// let room = try await client.join(room: "FRIENDS", updateHz: 10)
/// room.onMessage { msg in print(msg.type, msg.data) }
/// room.setMine(["x": 10, "y": 20])
/// ```
public enum Ludport {
    /// The hosted service. Server hosts, ports and regions always come from the join answer.
    public static let defaultBaseURL = URL(string: "https://api.ludport.com")!
    /// The protocol version this package speaks (hello `v`).
    public static let protocolVersion = 2
    /// This package's version, sent nowhere; for your logs.
    public static let version = "0.8.0"
}

extension Ludport {
    /// The region hosting a room, e.g. `Region(id: "us", name: "USA")`.
    public struct Region: Codable, Sendable, Equatable {
        public let id: String
        public let name: String
    }

    /// How a game shows the waiting line of a full game (see `Client.join`).
    public struct WaitInLine: Sendable {
        /// The player's place in line, 1 is next. Called when it changes.
        public var onPlace: (@MainActor @Sendable (_ place: Int) -> Void)?
        /// It is their turn: a seat is held for this many seconds. Leave it out to take the seat right away. To ask
        /// "still there?", return true to take the seat or false to give it up; with false, or too late, `join` throws
        /// `TURN_MISSED`. Not called when a room comes back after a lost connection.
        public var onTurn: (@MainActor @Sendable (_ seconds: Int) async -> Bool)?

        public init(
            onPlace: (@MainActor @Sendable (_ place: Int) -> Void)? = nil,
            onTurn: (@MainActor @Sendable (_ seconds: Int) async -> Bool)? = nil
        ) {
            self.onPlace = onPlace
            self.onTurn = onTurn
        }
    }

    /// Joins rooms of one game. Create one per game and keep it; it remembers the player.
    @MainActor
    public final class Client: RoomTransport {
        public let publicKey: String
        public let baseURL: URL
        /// Display name shown to other players (sent with every join).
        public var name: String?
        /// Marks this client's players as simulated test players (left out of metrics). For automated tests and
        /// development builds only: a shipped app must not set it.
        public let test: Bool
        /// Preferred region for new rooms (one of the game's regions). Usually leave it out.
        public var region: String?
        /// The version of your game's own messages, 1 to 65535. Raise it when a new version of the game sends something an
        /// old one can't read: players with different numbers then never share a room, and joining one by its code throws
        /// `FORMAT_MISMATCH`. Give every platform of the game the same number.
        public var format: Int?
        /// Time each of the game's regions before the first join without a room code, to start in the closest one. Takes a
        /// few round trips, once. When false, or when no region answers, the server goes by the player's continent.
        public var measuresLatency = true
        /// Round trips to the game's regions in ms, once measured.
        private var latency: [String: Int]?
        /// This device's player credentials once known. Keep them private.
        public private(set) var player: PlayerCredentials?

        /// What to do when Ludport no longer accepts the saved credentials (`PLAYER_AUTH_FAILED`). `true` (default):
        /// join once as a new player so the game keeps working; the old credentials are kept in `replacedPlayers` (the
        /// newest also in the store under "<publicKey>.replaced") and `onPlayerReplaced` is called. `false`: keep the
        /// saved player and make `join` throw `PLAYER_AUTH_FAILED`, for example when the player has progress to keep.
        public var replacePlayer = true
        /// Called after the saved player was replaced by a new one (see `replacePlayer`).
        public var onPlayerReplaced: ((_ previous: PlayerCredentials, _ current: PlayerCredentials) -> Void)?
        /// Earlier players of this client that Ludport stopped accepting, oldest first.
        public private(set) var replacedPlayers: [PlayerCredentials] = []
        static let maxReplaced = 5

        let session: URLSession
        private let store: (any PlayerStore)?
        private let pendingStore: (any PendingRedeemStore)?
        private var pendingInMemory: PendingRedeem?
        private var loaded = false
        /// True when `player` is known to be durably saved in the store (or there is nothing to save to).
        private var playerPersisted = false
        /// A join in progress: data calls wait for it so a join and a save at the same moment never make two players.
        private var joining = false
        private var joinWaiters: [CheckedContinuation<Void, Never>] = []
        /// A player registration in progress (POST /v1/players), shared by concurrent data calls.
        private var registering: Task<PlayerCredentials, Error>?

        /// - Parameters:
        ///   - publicKey: the game's public key (`pk_…`). It is not a secret and ships inside the app. Never put the
        ///     game's secret key or an account key in an app.
        ///   - player: credentials you manage yourself. When given, `playerStore` is not used.
        ///   - playerStore: where credentials are kept between launches; the Keychain by default.
        ///   - pendingStore: where an unfinished code redemption is kept between launches; UserDefaults by default.
        public init(
            publicKey: String,
            baseURL: URL = Ludport.defaultBaseURL,
            name: String? = nil,
            test: Bool = false,
            region: String? = nil,
            format: Int? = nil,
            player: PlayerCredentials? = nil,
            playerStore: (any PlayerStore)? = KeychainPlayerStore(),
            pendingStore: (any PendingRedeemStore)? = UserDefaultsPendingRedeemStore(),
            session: URLSession = .shared
        ) {
            self.publicKey = publicKey
            self.baseURL = baseURL
            self.name = name
            self.test = test
            self.region = region
            self.format = format
            self.player = player
            let s = player == nil ? playerStore : nil
            self.store = s
            self.pendingStore = player == nil ? pendingStore : nil
            self.loaded = player != nil
            self.playerPersisted = player != nil || s == nil
            self.session = session
        }

        /// Saved data in this game (switch it on in the game's settings first): `data.player` is this player's own
        /// progress (get, list, set, update, undo, delete, deleteAll), `data.game` the creator's configuration
        /// (get, list). Kept across rooms, servers and regions; see docs/SAVED_DATA.md. Holds no state of its own:
        /// each access returns a fresh view over this client.
        public var data: Ludport.SavedData { Ludport.SavedData(transport: self) }

        /// Global leaderboards, across rooms, servers and regions; no room needed: `submit(board, score:)` when a run
        /// or match ends, `top(board)` for the best scores and this player's place, `me(board)`, `list()` and
        /// `removeMine()`. Not cheat-proof: scores come from the player's device. See docs/LEADERBOARDS.md.
        public var leaderboards: Ludport.Leaderboards { Ludport.Leaderboards(transport: self, name: name) }

        /// Moving this player to another device (games with saved data or a leaderboard): `moveCode()` on the old device,
        /// `redeem(code)` on the new one; `recoveryCode()` and `confirmRecoveryCode()` for a lost device;
        /// `devices()` and `revokeDevice(id)`. See docs/SAVED_DATA.md "Another device".
        public var identity: Ludport.Identity { Ludport.Identity(transport: self) }

        /// Joins a room and returns once the room's snapshot has arrived.
        ///
        /// - Parameters:
        ///   - room: a room code to join or create (`[A-Z0-9_-]`, 1–32, upper-cased by the server). Leave it out to be
        ///     matched into an open room.
        ///   - updateHz: coalesce your own state changes to at most this many updates a second (1–60). Use it for
        ///     continuous movement. Above 30 only helps games with fast updates; the server's limit still caps what is
        ///     sent. Leave it out to send every change at once. Events (`send`) are never delayed.
        ///   - handlesAppLifecycle: on iOS and visionOS, close the connection when the app goes to the background and
        ///     join the same room again when it comes back (the system suspends background apps). Ignored on macOS,
        ///     where apps keep running when hidden.
        ///   - waitInLine: wait in line when the game is full, instead of throwing; only for games with the setting
        ///     `waitingLine`. `join` then returns once the player is in; show their place with `WaitInLine.onPlace`.
        ///     Cancelling the task leaves the line. A room that loses its connection also waits in line to come back.
        ///   - sendTimes: adds the room's time to your updates (about 10 bytes each), so others can draw you where you are
        ///     now with `room.smoothed(player, .init(now: true))`. For racing; `updateHz` 15 to 20 is then enough.
        /// - Throws: `MultiplayerError`; show `error.playerMessage` to players. `CancellationError` if the calling task
        ///   is cancelled before the room is joined: the connection attempt is closed and nothing keeps running.
        public func join(
            room: String? = nil, updateHz: Double? = nil, handlesAppLifecycle: Bool = true, waitInLine: WaitInLine? = nil,
            sendTimes: Bool = false
        ) async throws -> Room {
            if let hz = updateHz, !(hz >= 1 && hz <= 60) {
                throw MultiplayerError(code: "INVALID_REQUEST", message: "updateHz must be between 1 and 60.", fix: "Pass a value from 1 to 60, or leave it out.")
            }
            joining = true
            defer {
                joining = false
                let waiters = joinWaiters
                joinWaiters.removeAll()
                for w in waiters { w.resume() }
            }
            if room == nil {
                await measureRegions()
                try Task.checkCancellation()
            }
            let transport: any RoomTransport = waitInLine.map { LineTransport(client: self, line: $0) } ?? self
            let r = try await Room.join(transport: transport, room: room, updateHz: updateHz, sendTimes: sendTimes)
            if handlesAppLifecycle { r.observeAppLifecycle() }
            return r
        }

        /// Times the game's regions; kept for as long as this client lives, once one has answered.
        func measureRegions() async {
            guard measuresLatency, latency == nil, Ludport.isSecureBase(baseURL) else { return }
            latency = await RegionTimes.measure(api: apiBase, publicKey: publicKey, session: session)
        }

        // MARK: POST /v1/join

        private struct JoinRequest: Encodable {
            let publicKey: String
            let name: String?
            let room: String?
            let player: Ludport.PlayerCredentials?
            let region: String?
            let format: Int?
            let test: Bool?
            let wait: Wait?
            let place: Int?
            let ifFull: String?
            let latency: [String: Int]?
        }

        /// The first question of a player who would wait in line, or the ticket of their place.
        private enum Wait: Encodable {
            case start
            case ticket(String)

            func encode(to encoder: Encoder) throws {
                var c = encoder.singleValueContainer()
                switch self {
                case .start: try c.encode(true)
                case let .ticket(t): try c.encode(t)
                }
            }
        }

        private struct JoinAnswer: Decodable {
            struct Waiting: Decodable { let place: Int; let ticket: String }
            struct Turn: Decodable { let seconds: Int }
            struct APIError: Decodable { let code: String; let message: String?; let fix: String?; let newPlayerAllowed: Bool? }
            let token: String?
            let wsUrl: String?
            let room: String?
            let region: Region?
            let widenAfterSeconds: Int?
            let player: Ludport.PlayerCredentials?
            let error: APIError?
            let waiting: Waiting?
            let turn: Turn?
        }

        func openSocket(_ url: URL) -> RoomSocket { URLSessionRoomSocket(session: session, url: url) }

        private func ensureLoaded() throws {
            if loaded { return }
            guard let store else {
                playerPersisted = true
                loaded = true
                return
            }
            do {
                player = try store.read(publicKey: publicKey)
                playerPersisted = true
                loaded = true
            } catch let e as Ludport.PlayerStoreError {
                // Not cached: a store that is unavailable now can recover on the next call. A failed read is never
                // treated as "no player saved": that would silently register a new player on top of the saved one.
                throw Self.storageError(e)
            }
        }

        /// Status and storage errors: never contain credentials, only the system detail.
        static func storageError(_ e: PlayerStoreError) -> MultiplayerError {
            switch e.kind {
            case .unreadable:
                MultiplayerError(
                    code: "PLAYER_STORAGE_UNREADABLE",
                    message: "This device's saved player could not be read: the stored credentials are damaged.",
                    fix: "Don't delete the app's data or start over. Move the player to this device with a recovery code from another device, or restore the app's protected storage.",
                    underlying: e.detail
                )
            case .unavailable:
                MultiplayerError(
                    code: "PLAYER_STORAGE_UNAVAILABLE",
                    message: "This device's saved player could not be read right now (protected storage is unavailable).",
                    fix: "Try again in a moment; the device may be locked. The saved player is kept and no new player is created.",
                    underlying: e.detail
                )
            }
        }

        /// The player was issued by Ludport but the credentials could not be (verified) saved on this device.
        static func credentialsNotSavedError(_ e: PlayerStoreError) -> MultiplayerError {
            MultiplayerError(
                code: "PLAYER_CREDENTIALS_NOT_SAVED",
                message: "The player's credentials could not be saved on this device, so the change was not completed.",
                fix: "Check that the device can store data (storage space, keychain access) and try again; the same attempt resumes without using the code again.",
                underlying: e.detail
            )
        }

        /// Writes this device's in-memory player to the store if it is not durably saved there yet.
        func persistCurrentPlayerIfNeeded() throws {
            guard let store, let p = player, !playerPersisted else { return }
            do {
                try store.store(p, publicKey: publicKey)
                playerPersisted = true
            } catch let e as Ludport.PlayerStoreError {
                throw Self.credentialsNotSavedError(e)
            }
        }

        /// Asks for a single-use ticket. Called for the first join and again for every reconnect.
        func requestTicket(room: String?) async throws -> Ticket { try await requestTicket(room: room, line: nil) }
        func requestTicket(movingTo room: String) async throws -> Ticket {
            try await requestTicket(room: room, line: nil, orAnother: true)
        }

        func findWider(than room: String) async -> WiderRoom? {
            struct Question: Encodable {
                let publicKey: String
                let player: Ludport.PlayerCredentials
                let room: String
                let format: Int?
                let latency: [String: Int]?
            }
            guard Ludport.isSecureBase(baseURL), let player else { return nil }
            let question = Question(publicKey: publicKey, player: player, room: room, format: format, latency: latency)
            var req = URLRequest(url: baseURL.appendingPathComponent("v1/join/wider"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "content-type")
            req.timeoutInterval = 20
            req.httpBody = try? JSONEncoder().encode(question)
            guard let (data, response) = try? await session.data(for: req),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return try? JSONDecoder().decode(WiderRoom.self, from: data)
        }

        func requestTicket(room: String?, line: WaitInLine?, orAnother: Bool = false) async throws -> Ticket {
            // Joining sends and issues player credentials: https only, apart from a local test stack on localhost.
            guard Ludport.isSecureBase(baseURL) else { throw Ludport.insecureConnectionError() }
            try ensureLoaded()
            var (status, answer) = try await joinOrWait(room: room, line: line, orAnother: orAnother)
            // Saved credentials are no longer accepted. Only this exact answer counts: a network or server error never
            // replaces the player. Unless the game or the server said not to (a game that keeps saved data answers
            // newPlayerAllowed: false), join once as a new player and keep the old credentials.
            var previous: PlayerCredentials?
            if answer.error?.code == "PLAYER_AUTH_FAILED", answer.error?.newPlayerAllowed != false,
               let rejected = player, replacePlayer {
                previous = rejected
                player = nil
                do {
                    (status, answer) = try await joinOrWait(room: room, line: line, orAnother: orAnother)
                } catch {
                    player = rejected // the new join never answered: still the saved player
                    throw error
                }
            }
            guard (200..<300).contains(status), let token = answer.token, let ws = answer.wsUrl, let wsUrl = URL(string: ws) else {
                // The new join failed too: keep the saved player so nothing is lost.
                if let previous { player = previous }
                let e = answer.error
                throw MultiplayerError(
                    code: e?.code ?? "NODE_UNAVAILABLE",
                    message: e?.message ?? "Could not join (HTTP \(status)).",
                    fix: e?.fix ?? "Retry shortly."
                )
            }
            if let p = answer.player {
                let old = previous.flatMap { $0.id != p.id ? $0 : nil }
                let unchanged = player?.id == p.id && player?.secret == p.secret && playerPersisted
                if !unchanged {
                    // The server issued a new (or replaced) player: it is only this device's player once the store
                    // has verified it. On a store failure the saved identity is kept and the join fails cleanly.
                    do {
                        if let old { try store?.store(old, publicKey: "\(publicKey).replaced") }
                        try store?.store(p, publicKey: publicKey)
                    } catch let e as Ludport.PlayerStoreError {
                        if let previous {
                            player = previous // the saved identity stays; nothing was replaced
                            playerPersisted = true
                        } else {
                            // Keep the issued player in memory so the next attempt resumes the same identity,
                            // but do not pretend it is saved.
                            player = p
                            playerPersisted = false
                        }
                        throw Self.credentialsNotSavedError(e)
                    }
                    if let old {
                        // Keep the old credentials before the new ones overwrite them in the store.
                        replacedPlayers.removeAll { $0.id == old.id }
                        replacedPlayers.append(old)
                        if replacedPlayers.count > Self.maxReplaced { replacedPlayers.removeFirst(replacedPlayers.count - Self.maxReplaced) }
                    }
                    player = p
                    playerPersisted = true
                }
            } else if let old = previous {
                player = old // no new player was issued: nothing replaced
                previous = nil
            }
            if let previous, let current = player, current.id != previous.id { onPlayerReplaced?(previous, current) }
            return Ticket(
                token: token, wsUrl: wsUrl, room: answer.room, region: answer.region,
                widenAfterSeconds: answer.widenAfterSeconds
            )
        }

        /// One join, or with `line` as many questions as it takes until the player is in (ADR 0061).
        private func joinOrWait(room: String?, line: WaitInLine?, orAnother: Bool) async throws -> (Int, JoinAnswer) {
            guard let line else { return try await post(room: room, orAnother: orAnother) }
            var answer = try await post(room: room, wait: .start)
            var ticket: String?
            var place = 0
            do {
                while let waiting = answer.1.waiting {
                    ticket = waiting.ticket
                    if waiting.place != place {
                        place = waiting.place
                        line.onPlace?(place)
                    }
                    answer = try await askInLine(room: room, ticket: waiting.ticket, place: place)
                }
                if let turn = answer.1.turn, ticket != nil, let onTurn = line.onTurn, !(await Self.inTime(turn.seconds, onTurn)) {
                    try Task.checkCancellation()
                    throw MultiplayerError(
                        code: "TURN_MISSED",
                        message: "It was this player's turn, but the seat wasn't taken in time, so it went to the next in line.",
                        fix: "Call join() again to wait in line from the back."
                    )
                }
                try Task.checkCancellation()
                return answer
            } catch {
                // Cancelled, or given up: the place goes to the others now instead of when it runs out.
                if let ticket { leaveLine(ticket) }
                throw error
            }
        }

        /// The player's answer to "still there?": false when it doesn't come within `seconds`. The question's task is
        /// cancelled then, but not waited for: a dialog that ignores cancellation must not hold up the join.
        private static func inTime(_ seconds: Int, _ ask: @escaping @MainActor (Int) async -> Bool) async -> Bool {
            let answers = AsyncStream<Bool>.makeStream()
            let question = Task { @MainActor in answers.continuation.yield(await ask(seconds)) }
            let clock = Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                answers.continuation.yield(false)
            }
            defer {
                question.cancel()
                clock.cancel()
            }
            // Ends without a value when the caller's task is cancelled.
            for await answer in answers.stream { return answer }
            return false
        }

        /// Answers that pass by themselves: the player keeps their place and asks again.
        private static let tryAgainInLine: Set = ["NODE_UNAVAILABLE", "SERVER_AT_CAPACITY", "SERVER_MAINTENANCE", "RATE_LIMITED"]
        /// A player in line keeps trying this many seconds when Ludport can't be reached. Their place is kept for 30.
        private static let lineRetryFor: TimeInterval = 60

        private func askInLine(room: String?, ticket: String, place: Int) async throws -> (Int, JoinAnswer) {
            let giveUpAt = Date().addingTimeInterval(Self.lineRetryFor)
            var pause = 0.5
            while true {
                let result: Result<(Int, JoinAnswer), Error>
                do {
                    let answer = try await post(room: room, wait: .ticket(ticket), place: place)
                    guard let code = answer.1.error?.code, Self.tryAgainInLine.contains(code) else { return answer }
                    result = .success(answer)
                } catch let e as MultiplayerError {
                    result = .failure(e)
                }
                // A cancelled request looks like a network error.
                try Task.checkCancellation()
                if Date() > giveUpAt { return try result.get() }
                try await Task.sleep(nanoseconds: UInt64(pause * Double.random(in: 0.5...1) * 1_000_000_000))
                pause = min(pause * 2, 5)
            }
        }

        private func leaveLine(_ ticket: String) {
            var req = URLRequest(url: baseURL.appendingPathComponent("v1/join/leave"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "content-type")
            req.httpBody = try? JSONEncoder().encode(["ticket": ticket])
            let request = req
            let session = self.session
            Task.detached { _ = try? await session.data(for: request) }
        }

        private func post(room: String?, wait: Wait? = nil, place: Int? = nil, orAnother: Bool = false) async throws -> (Int, JoinAnswer) {
            var req = URLRequest(url: baseURL.appendingPathComponent("v1/join"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "content-type")
            // In line the answer waits for news, at most 20 seconds, so it may take longer than others.
            req.timeoutInterval = place == nil ? 20 : 35
            req.httpBody = try JSONEncoder().encode(JoinRequest(
                publicKey: publicKey, name: name, room: room, player: player, region: region, format: format,
                test: test ? true : nil, wait: wait, place: place, ifFull: orAnother ? "another" : nil,
                latency: room == nil ? latency : nil
            ))
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.data(for: req)
            } catch {
                throw Ludport.MultiplayerError.network(error)
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let answer = try? JSONDecoder().decode(JoinAnswer.self, from: data) else {
                throw MultiplayerError(code: "NODE_UNAVAILABLE", message: "The join answer was not JSON (HTTP \(status)).", fix: "Retry shortly.")
            }
            return (status, answer)
        }
    }
}

/// A room's way to its client when its player waits in line. Only the first join asks whether they are still there.
@MainActor
private final class LineTransport: RoomTransport {
    private let client: Ludport.Client
    private var line: Ludport.WaitInLine

    init(client: Ludport.Client, line: Ludport.WaitInLine) {
        self.client = client
        self.line = line
    }

    func requestTicket(room: String?) async throws -> Ticket {
        let ticket = try await client.requestTicket(room: room, line: line)
        line.onTurn = nil
        return ticket
    }

    func requestTicket(movingTo room: String) async throws -> Ticket { try await client.requestTicket(movingTo: room) }
    func findWider(than room: String) async -> WiderRoom? { await client.findWider(than: room) }
    func openSocket(_ url: URL) -> RoomSocket { client.openSocket(url) }
}

// Saved data and identity calls over HTTPS (ADR 0042, ADR 0043). The client provides the HTTP exchange; the data
// and identity APIs in SavedData.swift and Identity.swift hold the retries, operation ids and the code flow.

/// One HTTP attempt took longer than its timeout: the answer counts as lost and the call retries.
struct AttemptTimedOut: Error {}

extension Ludport.Client: Ludport.DataTransport {
    /// The API root without a trailing slash, for building data paths.
    var apiBase: String {
        baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// One HTTP attempt's answer: everything the retry logic needs, and `Sendable` for the timeout race.
    struct RawResponse: Sendable {
        let status: Int
        let retryAfter: Double?
        let body: JSONValue?
    }

    /// Races one attempt against its timeout, so a stalled connection counts as a lost answer and is retried.
    func withAttemptTimeout(_ timeoutMs: Double, _ body: @escaping @Sendable () async throws -> RawResponse) async throws -> RawResponse {
        try await withThrowingTaskGroup(of: RawResponse.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutMs * 1_000_000))
                throw AttemptTimedOut()
            }
            guard let first = try await group.next() else { throw AttemptTimedOut() }
            group.cancelAll()
            return first
        }
    }

    func request(method: String, path: String, body: JSONValue?, op: String?, auth: String?, timeoutMs: Double) async throws
        -> (status: Int, retryAfter: Double?, body: JSONValue?) {
        guard let url = URL(string: apiBase + path) else {
            throw Ludport.MultiplayerError(code: "INVALID_REQUEST", message: "The data path is not a valid URL.", fix: "Check the public key and key names.")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeoutMs / 1000
        if body != nil {
            req.setValue("application/json", forHTTPHeaderField: "content-type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        if let auth { req.setValue(auth, forHTTPHeaderField: "authorization") }
        if let op { req.setValue(op, forHTTPHeaderField: "idempotency-key") }
        let request = req
        let session = self.session
        let raw = try await withAttemptTimeout(timeoutMs) { @Sendable in
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            let after = http?.value(forHTTPHeaderField: "retry-after").flatMap(Double.init)
            let payload = try? JSONDecoder().decode(JSONValue.self, from: data)
            return RawResponse(status: status, retryAfter: after, body: payload)
        }
        return (raw.status, raw.retryAfter, raw.body)
    }

    func fail(_ info: Ludport.DataErrorInfo) -> Ludport.MultiplayerError {
        Ludport.MultiplayerError(code: info.code, message: info.message, fix: info.fix, details: info.details)
    }

    /// This device's current player without loading or registering (nil when there is none).
    func activePlayer() -> Ludport.PlayerCredentials? { player }

    /// This device's player, read from the store if needed; nil when there is none or the store can't be read now.
    func knownPlayer() -> Ludport.PlayerCredentials? {
        try? ensureLoaded()
        return player
    }

    /// True when the client has a store for new credentials (the Keychain by default).
    var canPersistCredentials: Bool { store != nil }

    /// This device's player for a data call; registers one only when there is none (never replaces a saved one).
    /// A join and a registration at the same moment never make two players: each waits for the other.
    func player() async throws -> Ludport.PlayerCredentials {
        try ensureLoaded()
        if let p = player {
            try persistCurrentPlayerIfNeeded()
            return p
        }
        if joining {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in joinWaiters.append(c) }
            if let p = player {
                try persistCurrentPlayerIfNeeded()
                return p
            }
        }
        if let r = registering { return try await r.value }
        let task = Task { () throws -> Ludport.PlayerCredentials in
            defer { registering = nil }
            return try await registerPlayer()
        }
        registering = task
        return try await task.value
    }

    private struct RegisterAnswer: Decodable {
        struct APIError: Decodable {
            let code: String
            let message: String?
            let fix: String?
        }
        let player: Ludport.PlayerCredentials?
        let error: APIError?
    }

    /// POST /v1/players: a new player without joining a room, for loading at the title screen (ADR 0042).
    private func registerPlayer() async throws -> Ludport.PlayerCredentials {
        guard Ludport.isSecureBase(baseURL) else { throw Ludport.insecureConnectionError() }
        var req = URLRequest(url: URL(string: apiBase + "/v1/players")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.timeoutInterval = 20
        struct Body: Encodable {
            let publicKey: String
            let name: String?
            let test: Bool?
        }
        req.httpBody = try JSONEncoder().encode(Body(publicKey: publicKey, name: name, test: test ? true : nil))
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw Ludport.MultiplayerError.network(error)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let answer = try? JSONDecoder().decode(RegisterAnswer.self, from: data)
        guard (200..<300).contains(status), let p = answer?.player else {
            let e = answer?.error
            throw Ludport.MultiplayerError(
                code: e?.code ?? "NODE_UNAVAILABLE",
                message: e?.message ?? "Could not register (HTTP \(status)).",
                fix: e?.fix ?? "Retry shortly."
            )
        }
        // The server already issued this player: keep it in memory even if the calling task is cancelled now, and
        // only hand it out once the store has verified it is saved.
        if player == nil {
            player = p
            playerPersisted = false
        }
        try persistCurrentPlayerIfNeeded()
        return p
    }
}

extension Ludport.Client: Ludport.IdentityTransport {
    func ready() async throws { try ensureLoaded() }
    func current() -> Ludport.PlayerCredentials? { player }

    @discardableResult
    func become(_ next: Ludport.PlayerCredentials) throws -> Ludport.PlayerCredentials? {
        let before = player
        if let store {
            do {
                if let old = before, old.id != next.id {
                    // Keep the old credentials before the new ones overwrite them in the store.
                    try store.store(old, publicKey: "\(publicKey).replaced")
                }
                try store.store(next, publicKey: publicKey)
            } catch let e as Ludport.PlayerStoreError {
                // Nothing changed: the existing identity stays in memory and in the store, and the caller keeps the
                // pending redemption, so the same attempt can resume once the store works again.
                throw Self.credentialsNotSavedError(e)
            }
        }
        if let old = before, old.id != next.id {
            replacedPlayers.removeAll { $0.id == old.id }
            replacedPlayers.append(old)
            if replacedPlayers.count > Self.maxReplaced { replacedPlayers.removeFirst(replacedPlayers.count - Self.maxReplaced) }
        }
        player = next
        playerPersisted = true
        return before
    }

    func forget() {
        player = nil
        store?.delete(publicKey: publicKey)
        setPending(nil)
    }

    func pending() -> Ludport.PendingRedeem? {
        pendingStore?.load(publicKey: publicKey) ?? pendingInMemory
    }

    func setPending(_ pending: Ludport.PendingRedeem?) {
        pendingInMemory = pending
        pendingStore?.save(pending, publicKey: publicKey)
    }
}
