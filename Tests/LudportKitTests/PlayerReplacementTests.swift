import Foundation
import Testing
@testable import LudportKit

/// Answers POST /v1/join from a fixed list, without a Ludport stack. `nil` drops the request (network error).
final class JoinStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answers: [(Int, String)?] = []
    nonisolated(unsafe) static var requests: [[String: Any]] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            stream.close()
            body = data
        }
        Self.requests.append((try? JSONSerialization.jsonObject(with: body ?? Data())) as? [String: Any] ?? [:])
        let answer = Self.answers.isEmpty ? nil : Self.answers.removeFirst()
        guard let (status, text) = answer else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func session(_ answers: [(Int, String)?]) -> URLSession {
        Self.answers = answers
        Self.requests = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [JoinStub.self]
        return URLSession(configuration: config)
    }
}

/// What the client does when the saved player is refused (PLAYER_AUTH_FAILED, ADR 0041).
@MainActor @Suite(.serialized) struct PlayerReplacementTests {
    let saved = Ludport.PlayerCredentials(id: "p_old", secret: "s_old")
    let refused = (401, #"{"error":{"code":"PLAYER_AUTH_FAILED","message":"m","fix":"f"}}"#)
    let ok = (200, #"{"token":"t1","wsUrl":"wss://node.test/v1/ws","room":"R1","player":{"id":"p_new","secret":"s_new"}}"#)

    func client(_ answers: [(Int, String)?], store: Ludport.MemoryPlayerStore) -> Ludport.Client {
        store.save(saved, publicKey: "pk_test")
        return Ludport.Client(publicKey: "pk_test", baseURL: URL(string: "https://api.test")!, playerStore: store,
                              session: JoinStub.session(answers))
    }

    @Test func secondJoinWithoutAnAnswerKeepsTheSavedPlayer() async {
        let store = Ludport.MemoryPlayerStore()
        let c = client([refused, nil], store: store)
        await #expect(throws: (any Error).self) { _ = try await c.requestTicket(room: nil) }
        // In memory too, so the next attempt sends the saved player again instead of registering a new one.
        #expect(c.player == saved)
        #expect(store.load(publicKey: "pk_test") == saved)
        #expect(c.replacedPlayers.isEmpty)
        #expect(JoinStub.requests.count == 2)
        #expect(JoinStub.requests[1]["player"] == nil)
    }

    @Test func refusedSecondJoinKeepsTheSavedPlayer() async {
        let store = Ludport.MemoryPlayerStore()
        let c = client([refused, (503, #"{"error":{"code":"NODE_UNAVAILABLE","message":"m","fix":"f"}}"#)], store: store)
        await #expect(throws: Ludport.MultiplayerError.self) { _ = try await c.requestTicket(room: nil) }
        #expect(c.player == saved)
        #expect(c.replacedPlayers.isEmpty)
        #expect(store.load(publicKey: "pk_test.replaced") == nil)
    }

    @Test func gameThatKeepsSavedDataNeverReplacesThePlayer() async {
        let store = Ludport.MemoryPlayerStore()
        let noNew = (401, #"{"error":{"code":"PLAYER_AUTH_FAILED","message":"m","fix":"f","newPlayerAllowed":false}}"#)
        let c = client([noNew, ok], store: store)
        await #expect(throws: Ludport.MultiplayerError.self) { _ = try await c.requestTicket(room: nil) }
        #expect(JoinStub.requests.count == 1)
        #expect(c.player == saved)
        #expect(c.replacedPlayers.isEmpty)
    }

    @Test func replacesOnlyAfterTheNewPlayerWasIssued() async throws {
        let store = Ludport.MemoryPlayerStore()
        let c = client([refused, ok], store: store)
        var seen: [String] = []
        c.onPlayerReplaced = { previous, current in seen.append("\(previous.id)->\(current.id)") }
        _ = try await c.requestTicket(room: nil)
        #expect(c.player?.id == "p_new")
        #expect(c.replacedPlayers == [saved])
        #expect(store.load(publicKey: "pk_test.replaced") == saved)
        #expect(seen == ["p_old->p_new"])
    }
}
