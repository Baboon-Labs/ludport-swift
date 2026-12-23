import Foundation

extension Ludport {
    /// One saved value (ADR 0042, docs/SAVED_DATA.md): the stored JSON, its `version` (pass it back when you change
    /// the key) and how much room it takes.
    public struct SavedValue: Codable, Sendable, Equatable {
        public let key: String
        public let value: JSONValue
        /// Pass this back when you change or delete the key.
        public let version: Int
        public let bytes: Int
        public let updatedAt: String
        /// True when `undo()` would bring back the previous version.
        public let canUndo: Bool
    }

    /// The answer to a saved change.
    public struct SavedWrite: Codable, Sendable, Equatable {
        public let key: String
        public let version: Int
        public let bytes: Int
        public let updatedAt: String
        /// false when the save was taken at a storage limit without keeping the old value for undo.
        public let undoKept: Bool?
        /// true when this answers a retry of a save that was already stored.
        public let replayed: Bool?
    }

    /// What an error from a data call carries, for the game to decide (`SAVED_DATA_VERSION_CONFLICT` has
    /// `details["currentVersion"]`).
    public struct DataErrorInfo: Error, Sendable, Equatable {
        public let code: String
        public let message: String
        public let fix: String
        public let details: JSONObject?
    }

    /// What saved data calls need from the client. LudportKit's client provides URLSession; tests provide fakes.
    @MainActor
    protocol DataTransport: AnyObject {
        var baseURL: URL { get }
        var publicKey: String { get }
        /// This device's player, registering one first if there is none yet (never replacing a saved one).
        func player() async throws -> PlayerCredentials
        /// This device's current player without registering or loading from the store (nil when there is none).
        func activePlayer() -> PlayerCredentials?
        /// This device's player when it has one, loaded from the store if needed; never registers one.
        func knownPlayer() -> PlayerCredentials?
        /// Whether the client can durably store new credentials (a player store is configured).
        var canPersistCredentials: Bool { get }
        /// One HTTP exchange. `auth` is the complete `Authorization` header value, resolved once per logical call so
        /// a retry can never be sent as a different player. Throws on network failure, timeout or cancellation (a
        /// cancellation rethrows as `CancellationError`); otherwise returns the status, the parsed `Retry-After`
        /// and the JSON body.
        func request(method: String, path: String, body: JSONValue?, op: String?, auth: String?, timeoutMs: Double) async throws
            -> (status: Int, retryAfter: Double?, body: JSONValue?)
        func fail(_ info: DataErrorInfo) -> MultiplayerError
    }

    /// Credentials and codes travel only over an encrypted connection; plain `http://` is accepted for localhost
    /// test stacks only (the same rule for identity, authenticated saved data and player registration).
    static func isSecureBase(_ url: URL) -> Bool {
        let host = url.host ?? ""
        let scheme = url.scheme ?? ""
        return scheme == "https" || ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)
    }

    static func insecureConnectionError() -> MultiplayerError {
        MultiplayerError(
            code: "INSECURE_CONNECTION",
            message: "Player credentials and codes are only sent over an encrypted connection.",
            fix: "Use Ludport's https:// address (the default in production). Plain http:// works only for a local test stack on localhost."
        )
    }

    /// How long one data attempt may take before it counts as lost and is retried (the JavaScript SDK's default).
    static let dataAttemptTimeoutMs: Double = 10_000
    /// How long one identity attempt may take (the identity calls are user actions on a settings screen).
    static let identityAttemptTimeoutMs: Double = 30_000

    @MainActor
    enum SavedDataCall {
        static let maxAttempts = 5
        static let maxUpdateRounds = 5
        static let retryable = Set(["SAVED_DATA_BUSY", "SAVED_DATA_RATE_LIMITED", "LEADERBOARD_BUSY", "LEADERBOARD_RATE_LIMITED"])
        static let unreachable = DataErrorInfo(
            code: "SAVED_DATA_UNREACHABLE",
            message: "Ludport could not be reached, so it is not known whether this was saved.",
            fix: "Keep the data in the game and save again later with update(), which reads what is stored first. Show 'Saved' only after a save resolves.",
            details: nil
        )

        static func opId() -> String { "op_\(UUID().uuidString)" }

        /// The device's player changed while one logical operation was running: nothing of it was written.
        static func playerChangedError() -> DataErrorInfo {
            DataErrorInfo(
                code: "PLAYER_CHANGED",
                message: "The player on this device changed while this save was in progress, so nothing was written.",
                fix: "Save again; the change will be saved for the player the device has now.",
                details: nil
            )
        }

        /// Milliseconds until the next attempt: exponential backoff with jitter, capped at 8 seconds.
        static func backoffMs(_ attempt: Int) -> Double {
            let step = min(8000.0, 250.0 * pow(2.0, Double(attempt)))
            return step * (0.5 + Double.random(in: 0...0.5))
        }

        static func error(from body: JSONValue?, fallback: DataErrorInfo) -> DataErrorInfo {
            guard let e = body?["error"], let code = e["code"]?.stringValue else { return fallback }
            return DataErrorInfo(
                code: code,
                message: e["message"]?.stringValue ?? fallback.message,
                fix: e["fix"]?.stringValue ?? fallback.fix,
                details: e["details"]?.objectValue
            )
        }

        /**
         * One call with retries: network failures, timeouts, `SAVED_DATA_BUSY`, rate limits and server errors are
         * retried with the same operation id, so a save that was stored but whose answer was lost is answered again
         * instead of stored twice. When every attempt fails without an answer, the outcome is unknown: the call
         * throws `SAVED_DATA_UNREACHABLE` and the game should keep its data and save again later (`update()` reads
         * first, so that is always safe). A `SAVED_DATA_NOT_FOUND` answer becomes nil when `notFoundAsNil` is set.
         *
         * `attempts` is 1 for operations that must not run twice after a lost answer (see `deleteAll()`). The
         * player's credentials are resolved once before the first attempt, or supplied with `identity` so one
         * logical operation (see `update()`) runs as the same player from start to end.
         */
        static func call<T: Decodable>(
            _ t: any DataTransport,
            _ method: String,
            _ path: String,
            body: JSONValue? = nil,
            op: String? = nil,
            auth: Bool = false,
            identity: PlayerCredentials? = nil,
            notFoundAsNil: Bool = false,
            timeoutMs: Double = Ludport.dataAttemptTimeoutMs,
            attempts: Int = maxAttempts,
            unreachable: DataErrorInfo = SavedDataCall.unreachable,
            decode: (JSONValue) throws -> T
        ) async throws -> T? {
            let authHeader: String?
            if auth {
                guard Ludport.isSecureBase(t.baseURL) else { throw t.fail(DataErrorInfo(code: "INSECURE_CONNECTION", message: Ludport.insecureConnectionError().message, fix: Ludport.insecureConnectionError().fix, details: nil)) }
                let p: PlayerCredentials
                if let identity { p = identity } else { p = try await t.player() }
                authHeader = "Player \(p.id):\(p.secret)"
            } else {
                authHeader = nil
            }
            var lastError: DataErrorInfo?
            for attempt in 0..<attempts {
                let outcome: (Int, Double?, JSONValue?)
                do {
                    outcome = try await t.request(method: method, path: path, body: body, op: op, auth: authHeader, timeoutMs: timeoutMs)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // A network failure or a timed-out attempt: the answer is lost, so retry (writes keep their op id).
                    lastError = nil
                    if attempt + 1 < attempts {
                        try await Task.sleep(nanoseconds: UInt64(backoffMs(attempt) * 1_000_000))
                    }
                    continue
                }
                let (status, headerAfter, payload) = outcome
                if (200..<300).contains(status) {
                    guard let payload else { throw t.fail(DataErrorInfo(code: "NODE_UNAVAILABLE", message: "The answer was not JSON.", fix: "Retry shortly.", details: nil)) }
                    return try decode(payload)
                }
                let err = error(from: payload, fallback: DataErrorInfo(code: "NODE_UNAVAILABLE", message: "Ludport did not answer.", fix: "Retry shortly.", details: nil))
                if err.code == "SAVED_DATA_NOT_FOUND", notFoundAsNil { return nil }
                if retryable.contains(err.code) || status >= 500 {
                    lastError = err
                    if attempt + 1 < attempts {
                        let after = headerAfter ?? err.details?["retryAfterSeconds"]?.doubleValue ?? 0
                        let wait = max(backoffMs(attempt), min(after, 30) * 1000)
                        try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000))
                    }
                    continue
                }
                throw t.fail(err)
            }
            if let last = lastError, retryable.contains(last.code) { throw t.fail(last) }
            throw t.fail(unreachable)
        }

        static func decode<T: Decodable>(_ type: T.Type, _ payload: JSONValue) throws -> T {
            try JSONDecoder().decode(T.self, from: JSONEncoder().encode(payload))
        }
    }

    /// Percent-encodes a path segment the same way the JavaScript SDK does.
    static func pathEscape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? s
    }

    /// One player's own saved data in this game. Private to the player: creators and agents never see it.
    ///
    /// Save at milestones (a level finished, settings closed), load at the title screen, never per frame. Every
    /// change names the version it replaces; `update()` does that for you, so a newer save on another device is
    /// never silently overwritten.
    @MainActor
    public struct PlayerData {
        let transport: any DataTransport
        private var base: String { "/v1/data/\(Ludport.pathEscape(transport.publicKey))/player" }

        /// The saved value under `key`, or nil when there is none yet (start a new player with defaults).
        public func get(_ key: String) async throws -> SavedValue? {
            try await get(key, identity: nil)
        }

        private func get(_ key: String, identity: PlayerCredentials?) async throws -> SavedValue? {
            try await SavedDataCall.call(transport, "GET", "\(base)/\(Ludport.pathEscape(key))", auth: true, identity: identity, notFoundAsNil: true, decode: { try SavedDataCall.decode(SavedValue.self, $0) })
        }

        /// All of this player's saved keys and values.
        public func list() async throws -> [SavedValue] {
            struct Entries: Decodable { let entries: [SavedValue] }
            return (try await SavedDataCall.call(transport, "GET", base, auth: true, decode: { try SavedDataCall.decode(Entries.self, $0) }))?.entries ?? []
        }

        /// Saves `value` under `key` in place of `version` (0 for a key that doesn't exist yet). Throws
        /// `SAVED_DATA_VERSION_CONFLICT` (with `details["currentVersion"]`) if another save came first; use
        /// `update()` to handle that.
        @discardableResult
        public func set(_ key: String, value: JSONValue, version: Int) async throws -> SavedWrite {
            try await set(key, value: value, version: version, identity: nil)
        }

        private func set(_ key: String, value: JSONValue, version: Int, identity: PlayerCredentials?) async throws -> SavedWrite {
            guard let w: SavedWrite = try await SavedDataCall.call(transport, "PUT", "\(base)/\(Ludport.pathEscape(key))", body: ["value": value, "version": .number(Double(version))], op: SavedDataCall.opId(), auth: true, identity: identity, decode: { try SavedDataCall.decode(SavedWrite.self, $0) }) else {
                throw transport.fail(DataErrorInfo(code: "NODE_UNAVAILABLE", message: "Ludport did not answer.", fix: "Retry shortly.", details: nil))
            }
            return w
        }

        /// Reads `key`, passes the stored value (nil for a new player) to `change`, and saves what it returns. If
        /// another device saved first, it reads again and calls `change` again, so the newest progress is the base.
        /// The whole read-change-save runs as the player this device had when it started: if the device's player
        /// changes meanwhile (a redemption or revocation), the save stops with `PLAYER_CHANGED` before writing.
        /// `canUndo` in the answer is true only when central kept the previous version (`undoKept`).
        public func update(_ key: String, change: (JSONValue?) -> JSONValue) async throws -> SavedValue {
            let identity = try await transport.player()
            for round in 0..<SavedDataCall.maxUpdateRounds {
                guard transport.activePlayer() == identity else { throw transport.fail(SavedDataCall.playerChangedError()) }
                let current = try await get(key, identity: identity)
                let value = change(current?.value)
                guard transport.activePlayer() == identity else { throw transport.fail(SavedDataCall.playerChangedError()) }
                do {
                    let w = try await set(key, value: value, version: current?.version ?? 0, identity: identity)
                    return SavedValue(key: w.key, value: value, version: w.version, bytes: w.bytes, updatedAt: w.updatedAt, canUndo: current != nil && w.undoKept != false)
                } catch let e as MultiplayerError where e.code == "SAVED_DATA_VERSION_CONFLICT" {
                    if round + 1 >= SavedDataCall.maxUpdateRounds { throw e }
                }
            }
            throw transport.fail(DataErrorInfo(code: "SAVED_DATA_VERSION_CONFLICT", message: "Too many saves landed in between.", fix: "Reload and try the change again.", details: nil))
        }

        /// Goes back to the previous version of `key` (once; undo again to return). `version` is the current version.
        @discardableResult
        public func undo(_ key: String, version: Int) async throws -> SavedWrite {
            guard let w: SavedWrite = try await SavedDataCall.call(transport, "POST", "\(base)/\(Ludport.pathEscape(key))/undo", body: ["version": .number(Double(version))], op: SavedDataCall.opId(), auth: true, decode: { try SavedDataCall.decode(SavedWrite.self, $0) }) else {
                throw transport.fail(DataErrorInfo(code: "NODE_UNAVAILABLE", message: "Ludport did not answer.", fix: "Retry shortly.", details: nil))
            }
            return w
        }

        /// Deletes `key` and its previous version. `version` is the current version. Returns false when it was
        /// already gone.
        public func delete(_ key: String, version: Int) async throws -> Bool {
            struct Deleted: Decodable { let deleted: Bool }
            let d: Deleted? = try await SavedDataCall.call(transport, "DELETE", "\(base)/\(Ludport.pathEscape(key))?version=\(version)", auth: true, decode: { try SavedDataCall.decode(Deleted.self, $0) })
            return d?.deleted ?? false
        }

        /// Deletes all of this player's saved data in this game (for a "delete my data" button).
        ///
        /// Not retried automatically: if the answer to a delete is lost, a second delete could erase progress another
        /// device saved in between. On `SAVED_DATA_UNREACHABLE`, load (`get`/`list`) to see what is left and call it
        /// again if needed.
        public func deleteAll() async throws -> Int {
            struct Deleted: Decodable { let deleted: Int }
            let d: Deleted? = try await SavedDataCall.call(transport, "DELETE", base, auth: true, attempts: 1, decode: { try SavedDataCall.decode(Deleted.self, $0) })
            return d?.deleted ?? 0
        }
    }

    /// The creator's game configuration: every player can read it; only the creator changes it (dashboard, MCP, API).
    @MainActor
    public struct GameData {
        let transport: any DataTransport
        private var base: String { "/v1/data/\(Ludport.pathEscape(transport.publicKey))/game" }

        /// The configuration value under `key`, or nil when there is none.
        public func get(_ key: String) async throws -> SavedValue? {
            try await SavedDataCall.call(transport, "GET", "\(base)/\(Ludport.pathEscape(key))", notFoundAsNil: true, decode: { try SavedDataCall.decode(SavedValue.self, $0) })
        }

        /// All configuration keys and values.
        public func list() async throws -> [SavedValue] {
            struct Entries: Decodable { let entries: [SavedValue] }
            return (try await SavedDataCall.call(transport, "GET", base, decode: { try SavedDataCall.decode(Entries.self, $0) }))?.entries ?? []
        }
    }

    /// Saved data in this game: `player` is this player's own progress, `game` the creator's configuration.
    @MainActor
    public struct SavedData {
        public let player: PlayerData
        public let game: GameData

        init(transport: any DataTransport) {
            player = PlayerData(transport: transport)
            game = GameData(transport: transport)
        }
    }

    /// An unfinished recovery redemption, kept on this device: its request id only, never the code (ADR 0043).
    public struct PendingRedeem: Codable, Sendable, Equatable {
        public let requestId: String
        /// Set once this device holds the new player and only the completion step is left.
        public let saved: Bool?

        public init(requestId: String, saved: Bool? = nil) {
            self.requestId = requestId
            self.saved = saved
        }
    }

    /// Where an unfinished recovery redemption is kept between launches (the request id is not the player's
    /// credentials; those stay in the player store).
    public protocol PendingRedeemStore {
        func load(publicKey: String) -> PendingRedeem?
        func save(_ pending: PendingRedeem?, publicKey: String)
    }

    /// The default: `UserDefaults`. The request id alone cannot be used without the code, so it needs no stronger
    /// protection (the JavaScript SDK keeps it in browser storage the same way).
    public struct UserDefaultsPendingRedeemStore: PendingRedeemStore {
        private let defaults: UserDefaults
        private let keyPrefix: String

        public init(defaults: UserDefaults = .standard, keyPrefix: String = "ludport.redeem.") {
            self.defaults = defaults
            self.keyPrefix = keyPrefix
        }

        public func load(publicKey: String) -> PendingRedeem? {
            guard let data = defaults.data(forKey: keyPrefix + publicKey) else { return nil }
            return try? JSONDecoder().decode(PendingRedeem.self, from: data)
        }

        public func save(_ pending: PendingRedeem?, publicKey: String) {
            let key = keyPrefix + publicKey
            if let pending, let data = try? JSONEncoder().encode(pending) {
                defaults.set(data, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
    }
}
