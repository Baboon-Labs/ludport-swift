import Foundation
import Security

extension Ludport {
    /// A player's identity in one game: the `id` other players see, and a `secret` that proves it. Created by the
    /// first join and handed out once. Keep the secret private: never log it or send it to analytics.
    public struct PlayerCredentials: Codable, Sendable, Equatable {
        public let id: String
        public let secret: String
        public init(id: String, secret: String) {
            self.id = id
            self.secret = secret
        }
    }

    /// Why credentials could not be read from or written to the device's store. Distinct from "no player saved yet"
    /// (`nil` from `read`), which is the only case in which the SDK may register a new player.
    public struct PlayerStoreError: Error, Sendable, Equatable {
        public enum Kind: Sendable, Equatable {
            /// The stored item exists but is damaged or cannot be decoded: it will not fix itself.
            case unreadable
            /// The store could not be reached right now (keychain locked or unavailable, storage full, file I/O
            /// error). Trying again later can work; the saved player must be kept until then.
            case unavailable
        }
        public let kind: Kind
        /// The system status or error text, for logs. Never holds credentials.
        public let detail: String

        public init(kind: Kind, detail: String) {
            self.kind = kind
            self.detail = detail
        }
    }

    /// Where the client keeps the player's credentials between launches.
    ///
    /// `load`/`save`/`delete` are the original calls. The client itself uses `read` and `store`: `read` tells "no
    /// player saved" (`nil`) apart from a store that failed (`PlayerStoreError`), and `store` must make the
    /// credentials durable and verified before returning, or throw `PlayerStoreError` with the previous value left
    /// in place. The default implementations of `read`/`store` call `load`/`save`, so existing stores still work
    /// while the built-in Keychain store implements the checked pair.
    public protocol PlayerStore: Sendable {
        func load(publicKey: String) -> PlayerCredentials?
        func save(_ credentials: PlayerCredentials, publicKey: String)
        func delete(publicKey: String)
        /// The saved credentials, `nil` when none are saved, or `PlayerStoreError` when the store failed.
        func read(publicKey: String) throws -> PlayerCredentials?
        /// Saves the credentials durably and verifies them; throws `PlayerStoreError` when they are not stored.
        func store(_ credentials: PlayerCredentials, publicKey: String) throws
    }

    /// The default store: one Keychain item per game (generic password; service "com.ludport.player", account = the
    /// game's public key), readable after the first unlock and never synced or restored to another device, so a
    /// restored phone does not become a second copy of the same player.
    public struct KeychainPlayerStore: PlayerStore {
        public let service: String
        public let accessGroup: String?

        public init(service: String = "com.ludport.player", accessGroup: String? = nil) {
            self.service = service
            self.accessGroup = accessGroup
        }

        private func query(_ publicKey: String) -> [String: Any] {
            var q: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: publicKey,
            ]
            if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
            return q
        }

        public func load(publicKey: String) -> PlayerCredentials? {
            try? read(publicKey: publicKey)
        }

        public func read(publicKey: String) throws -> PlayerCredentials? {
            var q = query(publicKey)
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var out: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &out)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = out as? Data else {
                throw PlayerStoreError(kind: .unavailable, detail: "Keychain read failed (OSStatus \(status))")
            }
            guard let credentials = try? JSONDecoder().decode(PlayerCredentials.self, from: data),
                  !credentials.id.isEmpty, !credentials.secret.isEmpty else {
                throw PlayerStoreError(kind: .unreadable, detail: "Keychain item could not be decoded")
            }
            return credentials
        }

        public func save(_ credentials: PlayerCredentials, publicKey: String) {
            _ = try? store(credentials, publicKey: publicKey)
        }

        public func store(_ credentials: PlayerCredentials, publicKey: String) throws {
            let status = saveReturningStatus(credentials, publicKey: publicKey)
            guard status == errSecSuccess else {
                throw PlayerStoreError(kind: .unavailable, detail: "Keychain write failed (OSStatus \(status))")
            }
            // Verified: the item must read back exactly as written before the caller may rely on it.
            guard let back = try read(publicKey: publicKey) else {
                throw PlayerStoreError(kind: .unavailable, detail: "Keychain item missing after write")
            }
            guard back == credentials else {
                throw PlayerStoreError(kind: .unavailable, detail: "Keychain item did not read back as written")
            }
        }

        /// Adds the item, or updates it when it already exists (errSecDuplicateItem).
        @discardableResult
        public func saveReturningStatus(_ credentials: PlayerCredentials, publicKey: String) -> OSStatus {
            guard let data = try? JSONEncoder().encode(credentials) else { return errSecParam }
            var add = query(publicKey)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            var status = SecItemAdd(add as CFDictionary, nil)
            if status == errSecDuplicateItem {
                let attrs: [String: Any] = [
                    kSecValueData as String: data,
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                ]
                status = SecItemUpdate(query(publicKey) as CFDictionary, attrs as CFDictionary)
            }
            return status
        }

        public func delete(publicKey: String) {
            SecItemDelete(query(publicKey) as CFDictionary)
        }
    }

    /// Keeps credentials in memory only (tests, or games that manage identity themselves).
    public final class MemoryPlayerStore: PlayerStore, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String: PlayerCredentials] = [:]
        public init() {}
        public func load(publicKey: String) -> PlayerCredentials? {
            lock.lock(); defer { lock.unlock() }
            return items[publicKey]
        }
        public func save(_ credentials: PlayerCredentials, publicKey: String) {
            lock.lock(); defer { lock.unlock() }
            items[publicKey] = credentials
        }
        public func delete(publicKey: String) {
            lock.lock(); defer { lock.unlock() }
            items.removeValue(forKey: publicKey)
        }
    }
}

/// Defaults for stores written before the checked pair existed: `read`/`store` fall back to `load`/`save`.
extension Ludport.PlayerStore {
    public func read(publicKey: String) throws -> Ludport.PlayerCredentials? { load(publicKey: publicKey) }
    public func store(_ credentials: Ludport.PlayerCredentials, publicKey: String) throws { save(credentials, publicKey: publicKey) }
}
