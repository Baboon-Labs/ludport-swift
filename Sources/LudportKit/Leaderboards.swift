import Foundation

extension Ludport {
    /// One of the game's global leaderboards (ADR 0049, docs/LEADERBOARDS.md).
    public struct Leaderboard: Codable, Sendable, Equatable {
        public let id: String
        public let name: String
        /// `"highest"` or `"lowest"`: which score ranks first.
        public let best: String
        /// `"number"`, or `"time"` when scores are milliseconds.
        public let format: String
        public let minScore: Double?
        public let maxScore: Double?
        /// Players on it.
        public let entries: Int
        public let createdAt: String
        public let resetAt: String?
    }

    /// One player's place: their best score. Equal scores rank by who got there first.
    public struct Standing: Codable, Sendable, Equatable {
        public let rank: Int
        /// Written by a player: show it as plain text.
        public let name: String
        public let score: Double
        public let achievedAt: String
        private let you: Bool?
        /// True for this device's player in `LeaderboardPage.top`.
        public var isYou: Bool { you ?? false }
    }

    public struct LeaderboardPage: Codable, Sendable, Equatable {
        public let board: Leaderboard
        /// Best first.
        public let top: [Standing]
        /// This player's own place, also when it is outside `top`; nil without a score.
        public let you: Standing?
    }

    /// The answer to a submitted score.
    public struct ScoreResult: Codable, Sendable, Equatable {
        /// True when this is the player's new best. A score that isn't better changes nothing.
        public let improved: Bool
        /// The player's best and rank now.
        public let you: Standing
        /// Players on the leaderboard.
        public let entries: Int
        /// true when this answers a retry of a score that was already stored.
        public let replayed: Bool?
    }

    /// Global leaderboards: one ranking for the whole game, across rooms, servers and regions. No room is needed, so
    /// single-player games can use them too. Create a leaderboard first (dashboard, or the MCP tool
    /// `manage_leaderboards`).
    ///
    /// Send a score when a run or match ends, not while playing. Scores come from the player's device, so they are
    /// fine for casual games but not cheat-proof.
    @MainActor
    public struct Leaderboards {
        let transport: any DataTransport
        let name: String?
        private var base: String { "/v1/leaderboards/\(Ludport.pathEscape(transport.publicKey))" }

        private static let unreachable = DataErrorInfo(
            code: "LEADERBOARD_UNREACHABLE",
            message: "Ludport could not be reached, so it is not known whether this score was stored.",
            fix: "Keep the score and send it again later: only a better score changes the leaderboard, so sending it twice is safe.",
            details: nil
        )

        private func call<T: Decodable>(
            _ type: T.Type, _ method: String, _ path: String, body: JSONValue? = nil, op: String? = nil, player: PlayerCredentials? = nil
        ) async throws -> T {
            let r: T? = try await SavedDataCall.call(
                transport, method, path, body: body, op: op, auth: player != nil, identity: player,
                unreachable: Self.unreachable, decode: { try SavedDataCall.decode(T.self, $0) }
            )
            guard let r else { throw transport.fail(Self.unreachable) }
            return r
        }

        /// This device's player, registered if needed. A game without leaderboards refuses that as saved data being off.
        private func player() async throws -> PlayerCredentials {
            do {
                return try await transport.player()
            } catch let e as MultiplayerError where e.code == "SAVED_DATA_OFF" {
                throw transport.fail(DataErrorInfo(
                    code: "LEADERBOARDS_OFF",
                    message: "Leaderboards are not open for this game.",
                    fix: "Create a leaderboard first (dashboard, or manage_leaderboards with action: 'create').",
                    details: nil
                ))
            }
        }

        /// The game's leaderboards.
        public func list() async throws -> [Leaderboard] {
            struct Boards: Decodable { let leaderboards: [Leaderboard] }
            return try await call(Boards.self, "GET", base).leaderboards
        }

        /// Sends a score when a run or match ends. Only a better score than the player's best is stored, so sending
        /// one twice is safe. Times are milliseconds.
        ///
        /// - Parameter name: what everyone sees; without it, the client's name.
        @discardableResult
        public func submit(_ board: String, score: Double, name: String? = nil) async throws -> ScoreResult {
            var body: [String: JSONValue] = ["score": .number(score)]
            if let shown = name ?? self.name { body["name"] = .string(shown) }
            return try await call(
                ScoreResult.self, "POST", "\(base)/\(Ludport.pathEscape(board))/scores",
                body: .object(body), op: SavedDataCall.opId(), player: try await player()
            )
        }

        /// The best scores (`limit` at most 100) and this player's own place. Registers no player.
        public func top(_ board: String, limit: Int = 10, offset: Int = 0) async throws -> LeaderboardPage {
            try await call(
                LeaderboardPage.self, "GET", "\(base)/\(Ludport.pathEscape(board))?limit=\(limit)&offset=\(offset)",
                player: transport.knownPlayer()
            )
        }

        /// This player's rank and personal best, or nil without a score.
        public func me(_ board: String) async throws -> Standing? {
            guard transport.knownPlayer() != nil else { return nil }
            return try await top(board, limit: 1).you
        }

        /// Removes this player's scores from every leaderboard of the game (for a "delete my data" button). Returns
        /// how many were removed.
        @discardableResult
        public func removeMine() async throws -> Int {
            guard let player = transport.knownPlayer() else { return 0 }
            struct Removed: Decodable { let removed: Int }
            return try await call(Removed.self, "DELETE", "\(base)/player", player: player).removed
        }
    }
}
