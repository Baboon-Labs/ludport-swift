import Foundation

// Which of the game's regions is closest: each one's /ping is timed before the first join, the same way as in the
// JavaScript SDK (measureRegions). The server then ranks the regions; without times it goes by continent.

enum RegionTimes {
    /// How long the region list may take before the join goes on without times.
    static let discoveryTimeout: TimeInterval = 2.5
    /// How long one request to a region may take.
    static let probeTimeout: TimeInterval = 2
    /// How long all of them together may take; regions that answered by then are kept.
    static let phaseTimeout: TimeInterval = 3.5
    static let probesPerRegion = 3
    static let maxRegions = 12

    private struct Listing: Decodable {
        struct Region: Decodable {
            let id: String
            let probeUrl: String
        }
        let measure: Bool?
        let regions: [Region]?
    }

    /// Round trips in ms by region id, or nil when there is nothing to choose or nothing answered. Never throws: a join
    /// must not fail because of this.
    static func measure(api: String, publicKey: String, session: URLSession, phaseTimeout: TimeInterval = phaseTimeout) async -> [String: Int]? {
        guard var list = URLComponents(string: api + "/v1/regions") else { return nil }
        list.queryItems = [URLQueryItem(name: "publicKey", value: publicKey)]
        guard let url = list.url,
              let (data, status) = await get(url, timeout: discoveryTimeout, session), status == 200,
              let listing = try? JSONDecoder().decode(Listing.self, from: data),
              listing.measure == true, let regions = listing.regions
        else { return nil }
        let secure = api.lowercased().hasPrefix("https://")
        let times = await withTaskGroup(of: (String, Int)?.self) { group in
            var open = 0
            for r in regions.prefix(maxRegions) {
                guard let probe = probeURL(r.probeUrl, secure: secure) else { continue }
                open += 1
                group.addTask { await time(probe, session).map { (r.id, $0) } ?? (r.id, -1) }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(phaseTimeout * 1_000_000_000))
                return nil
            }
            var times: [String: Int] = [:]
            while open > 0, let next = await group.next(), let (id, ms) = next {
                open -= 1
                if ms >= 0 { times[id] = ms }
            }
            group.cancelAll()
            return times
        }
        return times.isEmpty ? nil : times
    }

    /// Only a plain /ping address, over https unless the API itself is a local http one.
    static func probeURL(_ text: String, secure: Bool) -> URLComponents? {
        guard let u = URLComponents(string: text), u.host?.isEmpty == false, u.path == "/ping",
              u.user == nil, u.password == nil,
              u.scheme == "https" || (!secure && u.scheme == "http")
        else { return nil }
        return u
    }

    /// The best round trip. The first request also opens the connection, so it doesn't count.
    private static func time(_ probe: URLComponents, _ session: URLSession) async -> Int? {
        var best: Double?
        for i in 0..<probesPerRegion {
            var u = probe
            u.queryItems = [URLQueryItem(name: "t", value: "\(Int(Date().timeIntervalSince1970 * 1000))-\(i)")]
            guard let url = u.url else { return nil }
            let start = ProcessInfo.processInfo.systemUptime
            // Anything but the empty 204 of a game server (an error page, a login portal) is not a sample.
            guard let (_, status) = await get(url, timeout: probeTimeout, session), status == 204 else { break }
            let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
            if i > 0 { best = min(best ?? ms, ms) }
        }
        return best.map { Int($0.rounded()) }
    }

    private static func get(_ url: URL, timeout: TimeInterval, _ session: URLSession) async -> (Data, Int)? {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpShouldHandleCookies = false
        guard let (data, response) = try? await session.data(for: req, delegate: NoRedirects()) else { return nil }
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
