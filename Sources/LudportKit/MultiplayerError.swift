import Foundation
#if os(macOS)
import Security
#endif

extension Ludport {
    /// An error from Ludport: a stable `code`, a developer `message`, a `fix`, and `playerMessage`, a sentence that is
    /// safe to show players (no codes or jargon). Codes are listed at https://docs.ludport.com/help/errors/.
    public struct MultiplayerError: Error, LocalizedError, Sendable, Equatable, CustomStringConvertible {
        public let code: String
        public let message: String
        public let fix: String
        /// A sentence to show players.
        public let playerMessage: String
        /// The system error behind a client-side code (for example the URLError), for logs.
        public let underlying: String?
        /// Extra facts from Ludport, such as `currentVersion` on `SAVED_DATA_VERSION_CONFLICT`.
        public let details: JSONObject?

        public init(code: String, message: String, fix: String, underlying: String? = nil, details: JSONObject? = nil) {
            self.code = code
            self.message = message
            self.fix = fix
            self.underlying = underlying
            self.details = details
            self.playerMessage = Self.playerMessages[code] ?? Self.playerFallback
        }

        public var errorDescription: String? { "\(message) Fix: \(fix)" }
        public var description: String { "\(code): \(message) Fix: \(fix)" + (underlying.map { " (\($0))" } ?? "") }

        /// True when the room, the server or the game is full; show `playerMessage` and let the player try later.
        public var isCapacity: Bool { Self.capacityCodes.contains(code) }

        /// False for errors that joining again cannot fix (the game is gone, the app is too old, the network is
        /// blocked by the app's own configuration). The room stops reconnecting on these.
        public var isRetryable: Bool { !Self.permanentCodes.contains(code) }

        // Same text as the Ludport JavaScript SDK's player messages.
        static let tryAgain = "Couldn't connect to the game. Try again in a moment."
        static let full = "This game is full right now. Try again soon."
        static let playerFallback = tryAgain
        static let playerMessages: [String: String] = [
            "HELLO_REQUIRED": tryAgain,
            "HELLO_TIMEOUT": tryAgain,
            "UNSUPPORTED_VERSION": "This version of the game is out of date. Please update or reload it.",
            "TOKEN_INVALID": tryAgain,
            "TOKEN_REUSED": tryAgain,
            "TRANSPORT_NOT_ALLOWED": tryAgain,
            "ROOM_FULL": "This room is full. Try another room.",
            "TURN_MISSED": "You weren't there when it was your turn. Join again to get back in line.",
            "GAME_AT_CAPACITY": full,
            "PLAYER_AUTH_FAILED": tryAgain,
            "TOO_MANY_NEW_PLAYERS": "Too many players joined from your network. Try again later.",
            "TOO_MANY_CONNECTIONS": "Too many players are connected from your network. Try again later.",
            "GAME_NOT_FOUND": "This game isn't available right now.",
            "NODE_UNAVAILABLE": tryAgain,
            "ACCOUNT_PLAYER_LIMIT": full,
            "QUOTA_EXCEEDED": full,
            "ACCOUNT_SUSPENDED": "This game isn't available right now.",
            "SERVER_AT_CAPACITY": full,
            "CONNECTIONS_PAUSED": "The game is under short maintenance. Try again in a few minutes.",
            "GAME_ARCHIVED": "This game isn't available right now.",
            "SERVER_MAINTENANCE": "Reconnecting to the game…",
            "REGION_UNAVAILABLE": full,
            "REGION_NOT_ALLOWED": tryAgain,
            "ROOM_ON_OTHER_SERVER": tryAgain,
            "NETWORK_UNAVAILABLE": "No internet connection. Check your connection and try again.",
            "NETWORK_BLOCKED": tryAgain,
            "PLAYER_IDLE": "You were away for a while, so the game disconnected you. Rejoin to keep playing.",
            "PLAYER_STORAGE_UNAVAILABLE": "Couldn't read your saved player right now. Try again in a moment.",
            "PLAYER_STORAGE_UNREADABLE": "Your saved player on this device is damaged. Don't start over: move your progress with a recovery code from another device.",
            "PLAYER_CREDENTIALS_NOT_SAVED": "Couldn't save your player on this device, so nothing changed. Try again in a moment.",
            "PLAYER_STORAGE_REQUIRED": "This game can't move your progress on this device right now. Your code was not used.",
            "PLAYER_CHANGED": "The player changed while saving. Try again.",
            "WORLD_UNAVAILABLE": tryAgain,
            "WORLD_LIMIT_REACHED": "This game has reached its limit of saved rooms. Join an existing room instead.",
        ]
        static let capacityCodes: Set<String> = [
            "ROOM_FULL", "GAME_AT_CAPACITY", "ACCOUNT_PLAYER_LIMIT", "SERVER_AT_CAPACITY", "QUOTA_EXCEEDED",
            "CONNECTIONS_PAUSED", "REGION_UNAVAILABLE",
        ]
        static let permanentCodes: Set<String> = [
            "GAME_NOT_FOUND", "GAME_ARCHIVED", "ACCOUNT_SUSPENDED", "UNSUPPORTED_VERSION", "TRANSPORT_NOT_ALLOWED",
            "INVALID_REQUEST", "NETWORK_BLOCKED", "PLAYER_IDLE", "WORLD_LIMIT_REACHED",
        ]

        // Same code and text as the JS SDK for a join cancelled by the caller.
        static let closedByCaller = MultiplayerError(code: "NODE_UNAVAILABLE", message: "Connection closed by caller.", fix: "Join again.")

        // Message and fix: the same text as the server's list of error codes.
        static let networkUnavailable = (
            message: "The device couldn't reach Ludport over the network.",
            fix: "Check the device's internet connection. A room that was already joined keeps trying by itself."
        )
        static let networkBlocked = (
            message: "macOS blocked the connection: the app runs in the App Sandbox without permission for outgoing connections.",
            fix: "In Xcode: target > Signing & Capabilities > App Sandbox > check Outgoing Connections (Client), which adds the entitlement com.apple.security.network.client."
        )

        /// Whether this app may open outgoing connections, read from its own entitlements.
        enum SandboxNetwork: Sendable {
            /// Not sandboxed, or sandboxed with Outgoing Connections (Client).
            case allowed
            /// Sandboxed, and the entitlement com.apple.security.network.client is confirmed missing.
            case blocked
            /// The entitlements could not be read.
            case unknown

            #if os(macOS)
            static let current: SandboxNetwork = {
                guard let task = SecTaskCreateFromSelf(nil) else { return .unknown }
                /// nil: could not be read; false: absent or false.
                func flag(_ name: String) -> Bool? {
                    var error: Unmanaged<CFError>?
                    let value = SecTaskCopyValueForEntitlement(task, name as CFString, &error)
                    if let error {
                        _ = error.takeRetainedValue()
                        return nil
                    }
                    return (value as? NSNumber)?.boolValue ?? false
                }
                guard let sandboxed = flag("com.apple.security.app-sandbox") else { return .unknown }
                if !sandboxed { return .allowed }
                // A helper that inherits its parent's sandbox has its parent's network rights, not its own.
                guard let inherits = flag("com.apple.security.inherit"), !inherits else { return .unknown }
                guard let client = flag("com.apple.security.network.client") else { return .unknown }
                return client ? .allowed : .blocked
            }()
            #else
            static let current: SandboxNetwork = .allowed
            #endif
        }

        /// Turns a URLSession error into a MultiplayerError.
        static func network(_ error: Error) -> MultiplayerError { network(error, sandbox: .current) }

        /// A sandboxed Mac app without the Outgoing Connections capability gets NSURLErrorCannotFindHost (-1003) for
        /// every request, which looks like a DNS failure. Only when the entitlement is confirmed missing is that
        /// NETWORK_BLOCKED (permanent: the app must be rebuilt); a real DNS failure stays NETWORK_UNAVAILABLE and the
        /// room keeps retrying.
        static func network(_ error: Error, sandbox: SandboxNetwork) -> MultiplayerError {
            if let e = error as? MultiplayerError { return e }
            let u = error as? URLError
            if let u, u.code == .cannotFindHost, sandbox == .blocked {
                return MultiplayerError(code: "NETWORK_BLOCKED", message: networkBlocked.message, fix: networkBlocked.fix,
                                        underlying: "\(u.localizedDescription) (URLError \(u.code.rawValue))")
            }
            let detail = u.map { "\($0.localizedDescription) (URLError \($0.code.rawValue))" } ?? String(describing: error)
            return MultiplayerError(code: "NETWORK_UNAVAILABLE", message: networkUnavailable.message, fix: networkUnavailable.fix, underlying: detail)
        }
    }
}
