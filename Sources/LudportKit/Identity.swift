import Foundation

extension Ludport {
    /// A device that can still sign in as this player (ADR 0043, docs/SAVED_DATA.md "Another device").
    public struct DeviceInfo: Codable, Sendable, Equatable {
        /// "original" for the player's first device (and older copies of the game), else a device id.
        public let id: String
        public let label: String
        public let createdAt: String?
        public let lastSeenAt: String?
        /// This device.
        public let current: Bool
    }

    /// What redeeming a code did on this device.
    public struct Redeemed: Sendable, Equatable {
        /// "move" or "recovery".
        public let kind: String
        /// After a recovery code: the player's new recovery code. Show it once and ask them to keep it safe.
        public let recoveryCode: String?
        /// The player this device was before, if it was a different one (kept in `client.replacedPlayers`).
        public let previous: PlayerCredentials?
    }

    /// What identity calls need from the client, on top of the data transport.
    @MainActor
    protocol IdentityTransport: DataTransport {
        /// Loads this device's saved player before `current()` and `become()` are used. Throws when the saved player
        /// could not be read (never treated as "no player").
        func ready() async throws
        func current() -> PlayerCredentials?
        /// Makes these the device's player credentials, stored and verified like a first join, keeping the old ones
        /// if different. Throws (leaving the old identity and store untouched) when the store cannot save them.
        @discardableResult
        func become(_ player: PlayerCredentials) throws -> PlayerCredentials?
        /// This device's credentials stopped working on purpose (the device removed itself).
        func forget()
        /// An unfinished recovery redemption kept on this device (its request id only, never the code).
        func pending() -> PendingRedeem?
        func setPending(_ pending: PendingRedeem?)
    }

    /// Moving this player to another device (games with saved data). `moveCode()` on the old device gives a short
    /// code to type on the new one; `redeem(code)` makes this device the same player. For a lost device,
    /// `recoveryCode()` gives a long code the player keeps somewhere safe outside the device, and
    /// `confirmRecoveryCode(code)` makes it the one that counts once the player says they saved it (until then the
    /// earlier one keeps working). A redemption that stopped halfway (closed app, lost answer) resumes when the
    /// code is typed again on the same device, or with `resume()`.
    ///
    /// Codes and credentials only travel over HTTPS; these calls refuse plain `http://` except to localhost.
    @MainActor
    public struct Identity {
        let transport: any IdentityTransport
        private var base: String { "/v1/data/\(Ludport.pathEscape(transport.publicKey))/identity" }
        private var secure: Bool { Ludport.isSecureBase(transport.baseURL) }

        private struct CodeAnswer: Decodable {
            let code: String
            let expiresAt: String
        }
        private struct RecoveryAnswer: Decodable {
            let recoveryCode: String
        }
        private struct ConfirmAnswer: Decodable {
            let confirmed: Bool
        }
        private struct RedeemAnswer: Decodable {
            let kind: String
            let player: PlayerCredentials
            let recoveryCode: String?
            let completeRequired: Bool?
        }
        private struct CompleteAnswer: Decodable {
            let completed: Bool
            let recoveryCode: String
        }
        private struct DevicesAnswer: Decodable {
            let devices: [DeviceInfo]
            let hasRecoveryCode: Bool
        }
        private struct RevokeAnswer: Decodable {
            let removed: String
            let current: Bool
        }

        func requireSecure() throws {
            if !secure {
                let e = Ludport.insecureConnectionError()
                throw transport.fail(DataErrorInfo(code: e.code, message: e.message, fix: e.fix, details: nil))
            }
        }

        /// One call; repeated (up to 3 times) only where repeating is safe (`retry`). Network failures and timeouts
        /// retry with a short backoff; server errors retry only where the request id makes repeating safe.
        func call<T: Decodable>(
            _ method: String,
            _ path: String,
            body: JSONValue? = nil,
            auth: Bool = false,
            retry: Bool = false,
            decode: (JSONValue) throws -> T
        ) async throws -> T {
            try requireSecure()
            let attempts = retry ? 3 : 1
            let fallback = DataErrorInfo(code: "NODE_UNAVAILABLE", message: "Ludport did not answer.", fix: "Retry shortly.", details: nil)
            // The player's credentials are resolved once for the whole call: a retry after a redemption or revocation
            // must never run the same operation as a different player.
            let authHeader: String?
            if auth {
                let p = try await transport.player()
                authHeader = "Player \(p.id):\(p.secret)"
            } else {
                authHeader = nil
            }
            var last: Error?
            for attempt in 0..<attempts {
                // Only the transport's own failures are retried; an error answer is thrown as it is.
                let outcome: (Int, Double?, JSONValue?)
                do {
                    outcome = try await transport.request(method: method, path: "\(base)\(path)", body: body, op: nil, auth: authHeader, timeoutMs: Ludport.identityAttemptTimeoutMs)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    last = error
                    try await Task.sleep(nanoseconds: UInt64(300 * pow(2.0, Double(attempt)) * 1_000_000))
                    continue
                }
                let (status, _, payload) = outcome
                if (200..<300).contains(status) {
                    guard let payload else { throw transport.fail(DataErrorInfo(code: "NODE_UNAVAILABLE", message: "The answer was not JSON.", fix: "Retry shortly.", details: nil)) }
                    return try decode(payload)
                }
                if status >= 500, retry {
                    last = SavedDataCall.error(from: payload, fallback: fallback)
                    try await Task.sleep(nanoseconds: UInt64(300 * pow(2.0, Double(attempt)) * 1_000_000))
                    continue
                }
                throw transport.fail(SavedDataCall.error(from: payload, fallback: fallback))
            }
            if let info = last as? DataErrorInfo { throw transport.fail(info) }
            throw transport.fail(DataErrorInfo(
                code: "SAVED_DATA_UNREACHABLE",
                message: "Ludport could not be reached, so it is not known whether this went through.",
                fix: "Try again in a moment. A code that was used anyway can be made again on the other device.",
                details: nil
            ))
        }

        /// Recovery, step two: spends the typed code and makes the next one the player's. Safe to repeat.
        private func complete(_ requestId: String) async throws -> String {
            let r: CompleteAnswer = try await call("POST", "/redeem/complete", body: ["requestId": .string(requestId)], auth: true, retry: true, decode: { try SavedDataCall.decode(CompleteAnswer.self, $0) })
            return r.recoveryCode
        }

        /// A move code for this player, to type on the new device within 15 minutes. Each new code ends the last one.
        public func moveCode() async throws -> (code: String, expiresAt: String) {
            let r: CodeAnswer = try await call("POST", "/move-code", auth: true, decode: { try SavedDataCall.decode(CodeAnswer.self, $0) })
            return (r.code, r.expiresAt)
        }

        /// A new recovery code, shown once. Ask the player to keep it somewhere safe outside this device (a password
        /// manager, or on paper), then call `confirmRecoveryCode(code)`. Until then the earlier code keeps working.
        public func recoveryCode() async throws -> String {
            let r: RecoveryAnswer = try await call("POST", "/recovery-code", auth: true, decode: { try SavedDataCall.decode(RecoveryAnswer.self, $0) })
            return r.recoveryCode
        }

        /// The player saved the new recovery code: it replaces the earlier one.
        public func confirmRecoveryCode(_ code: String) async throws {
            let _: ConfirmAnswer = try await call("POST", "/recovery-code/confirm", body: ["recoveryCode": .string(code)], auth: true, retry: true, decode: { try SavedDataCall.decode(ConfirmAnswer.self, $0) })
        }

        /// Makes this device the player a move or recovery code belongs to. The player this device was before (if it
        /// was another one) is kept in `client.replacedPlayers`. A lost answer is repeated safely with the same
        /// request: the request id is kept on this device before anything is sent, so typing the code again resumes
        /// the same redemption instead of starting a second one, and a recovery code is spent only once this device
        /// has stored the player and completed (ADR 0043), so it is never lost on the way.
        /// A stored pending redemption whose request id has the expected shape; nil otherwise.
        private func validPending(_ p: PendingRedeem?) -> PendingRedeem? {
            guard let p else { return nil }
            let ok = p.requestId.range(of: "^[A-Za-z0-9_-]{16,128}$", options: .regularExpression) != nil
            return ok ? p : nil
        }

        public func redeem(_ code: String, label: String? = nil) async throws -> Redeemed {
            // Completion spends the recovery code and only a stored-and-verified player makes that safe: without a
            // player store (developer-managed credentials) redemption is refused before anything is sent.
            guard transport.canPersistCredentials else {
                throw transport.fail(DataErrorInfo(
                    code: "PLAYER_STORAGE_REQUIRED",
                    message: "This client can't complete a code redemption: it has no player store to keep the new credentials.",
                    fix: "Create the client without developer-managed player credentials so LudportKit keeps the player (the Keychain by default), or redeem codes without this client. The code was not used.",
                    details: nil
                ))
            }
            try await transport.ready()
            let pending = validPending(transport.pending()) ?? PendingRedeem(requestId: "r_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))")
            transport.setPending(pending)
            var bodyObject: JSONObject = ["code": .string(code), "requestId": .string(pending.requestId)]
            if let label { bodyObject["label"] = .string(label) }
            let r: RedeemAnswer = try await call("POST", "/redeem", body: .object(bodyObject), retry: true, decode: { try SavedDataCall.decode(RedeemAnswer.self, $0) })
            let before = transport.current()
            // Only once the new credentials are verifiably stored does this device become the player: on a store
            // failure the old identity stays and the pending redemption is kept, so the same attempt can resume and
            // a recovery code is never spent uncompleted.
            try transport.become(r.player)
            var recoveryCode = r.recoveryCode
            if r.completeRequired == true {
                transport.setPending(PendingRedeem(requestId: pending.requestId, saved: true))
                recoveryCode = try await complete(pending.requestId)
            }
            transport.setPending(nil)
            return Redeemed(kind: r.kind, recoveryCode: recoveryCode, previous: before.flatMap { $0.id != r.player.id ? $0 : nil })
        }

        /// Finishes a recovery that stopped after this device stored the player (the app closed, or the answer to the
        /// last step was lost). Returns the player's new recovery code to show again, or nil when nothing was
        /// waiting. Safe to call at every start.
        public func resume() async throws -> String? {
            try await transport.ready()
            guard let p = transport.pending(), p.saved == true, transport.current() != nil else { return nil }
            let recoveryCode = try await complete(p.requestId)
            transport.setPending(nil)
            return recoveryCode
        }

        /// The player's devices that can still sign in, and whether a confirmed recovery code exists.
        public func devices() async throws -> (devices: [DeviceInfo], hasRecoveryCode: Bool) {
            let r: DevicesAnswer = try await call("GET", "/devices", auth: true, decode: { try SavedDataCall.decode(DevicesAnswer.self, $0) })
            return (r.devices, r.hasRecoveryCode)
        }

        /// Removes a device: it can no longer load or save this player's data. Refused (`PLAYER_LAST_DEVICE`) for
        /// the player's only device when there is no recovery code. Removing this device forgets the player here.
        public func revokeDevice(_ deviceId: String) async throws {
            let r: RevokeAnswer = try await call("DELETE", "/devices/\(Ludport.pathEscape(deviceId))", auth: true, decode: { try SavedDataCall.decode(RevokeAnswer.self, $0) })
            if r.current { transport.forget() }
        }
    }
}
