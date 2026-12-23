import Foundation
import Testing
@testable import LudportKit

/// The room's map (ADR 0075) with made-up messages: unpacking, changes that cross, walking on and dropouts. The other
/// libraries have the same tests.
@MainActor @Suite struct RoomMapTests {
    /// One area as the server packs it, and pattern() is what is in it. The same as in the C library's test.
    static let packedHex =
        "789ced94410e8420100499f0ff3fef415d983998b8c6de96541d4c44698a96d82322fa74e979202e0ef4b7e5b9f9e8f3dc7ca4796e3efa" +
        "3c371f6d9e9b8f3ccfcd479fe7e623cd73f3d1e7b9f968f3dc7ce4796e3efa3c371f699e9b8f3ecfcd479be7e623cf73f3d1e7b9f948f3" +
        "dc7cf4796e3edabcf63b69fe11f87db60f6cb763c93173bbec2f279f5970cedef3d216caf428d3a34c8fbcfae1f71091fa2d7da7be5af5" +
        "497d4d7bca6f8ffbd47fdd5f9cf7ff3ff2fafd425fedbcaf56f657cf7beecb977c3ee3465fad9cf7d2d74b29fe71a3af2529fb2be7fde9" +
        "ff9f3fab7f7f000000000000000000000000000000000058980f588b1deb"
    static let packed = Data(stride(from: 0, to: packedHex.count, by: 2).map { i in
        let at = packedHex.index(packedHex.startIndex, offsetBy: i)
        return UInt8(packedHex[at...packedHex.index(after: at)], radix: 16)!
    })
    static func pattern(_ cell: Int) -> UInt8 {
        let (a, b, y) = (cell & 15, cell >> 4 & 15, cell >> 8)
        return y < 20 + ((a * b) >> 5) ? 1 + ((a * 7 + b * 3 + y) % 5 == 0 ? 2 : 0) : 0
    }

    final class Seen {
        var all: [String] = []
        var host = false
        var asked = 0
        func take() -> [String] {
            defer { all = [] }
            return all
        }
    }

    func start(_ settings: JSONObject = ["write": "anyone", "distance": 6]) -> (Ludport.RoomMap, Seen) {
        let seen = Seen()
        let map = Ludport.RoomMap(isHost: { seen.host }, changed: { seen.asked += 1 })
        map.onArea { seen.all.append("area \($0.x) \($0.z)") }
        map.onAreaGone { x, z in seen.all.append("gone \(x) \(z)") }
        map.onCell { seen.all.append("\($0.x) \($0.y) \($0.z) = \($0.value) \($0.from)") }
        map.connected(settings, fresh: false)
        return (map, seen)
    }

    func hex(_ d: Data?) -> String { (d ?? Data()).map { String(format: "%02x", $0) }.joined() }
    func area(_ map: Ludport.RoomMap, _ x: Int, _ z: Int, _ data: Data = Data(), part: Int = 0, of parts: Int = 1) {
        map.receive(.area(x: x, z: z, part: part, parts: parts, data: data))
    }

    @Test func unpacksAreas() throws {
        let cells = try #require(Ludport.RoomMap.unpack(Self.packed))
        #expect((0..<16384).allSatisfy { cells[$0] == Self.pattern($0) })
        #expect(Ludport.RoomMap.unpack(Data()) == [UInt8](repeating: 0, count: 16384))
        #expect(Ludport.RoomMap.unpack(Self.packed.prefix(60)) == nil)
        #expect(Ludport.RoomMap.unpack(Data([1, 2, 3])) == nil)
        var g = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            var bad = Self.packed
            for _ in 0..<3 { bad[Int.random(in: 0..<bad.count, using: &g)] = UInt8.random(in: 0...255, using: &g) }
            let out = Ludport.RoomMap.unpack(bad.prefix(Int.random(in: 0...bad.count, using: &g)))
            #expect(out == nil || out?.count == 16384)
        }
    }

    @Test func watchesReadsAndChanges() {
        let (map, seen) = start()
        #expect(!map.set(x: 0, y: 0, z: 0, to: 1) && map.next(now: 0, limit: 2048) == nil)
        map.watch(x: -1, z: 40, distance: 9)
        #expect(map.next(now: 0, limit: 2048)?.bytes == 6)
        #expect(hex(map.take(now: 0, limit: 2048)) == "15ffff000206")
        #expect(map.next(now: 0, limit: 2048) == nil)
        area(map, -1, 2, Self.packed.prefix(100), part: 0, of: 2)
        #expect(!map.has(x: -1, z: 40))
        area(map, -1, 2, Self.packed.dropFirst(100), part: 1, of: 2)
        area(map, 0, 2)
        #expect(seen.take() == ["area -16 32", "area 0 32"])
        #expect(map.get(x: -1, y: 3, z: 40) == Self.pattern(3 * 256 + 8 * 16 + 15) && map.areas.count == 2)
        #expect(map.get(x: 0, y: -1, z: 40) == 0 && map.get(x: 0, y: 64, z: 40) == 0)
        #expect(map.set(x: -1, y: 3, z: 40, to: 9) && map.set(x: -1, y: 3, z: 40, to: 10))
        #expect(!map.set(x: 0, y: 64, z: 40, to: 1) && !map.set(x: 0, y: 1, z: 100, to: 1))
        map.receive(.cells(from: "p_b", x: -1, z: 2, bytes: [3, 0x8F, 5, 3, 0x8E, 6]))
        #expect(seen.take() == ["-2 3 40 = 6 p_b"] && map.get(x: -1, y: 3, z: 40) == 10) // your newer change stays
        #expect(hex(map.take(now: 1, limit: 2048)) == "16ffff0002038f0a")
        #expect(map.set(x: 0, y: 63, z: 47, to: 11))
        #expect((map.next(now: 1.01, limit: 2048)?.wait ?? 0) > 0) // changes wait for each other
        #expect(hex(map.take(now: 2, limit: 2048)) == "16000000023ff00b")
        map.receive(.cells(from: "server", x: 0, z: 2, bytes: [0x3F, 0xF0, 0]))
        #expect(seen.take() == ["0 63 47 = 0 server"]) // taken back
        for i in 0..<1000 { map.set(x: i & 15, y: i >> 8, z: 32 + (i >> 4 & 15), to: 7) }
        #expect(map.take(now: 3, limit: 2048)?.count == 5 + 681 * 3)
        #expect(map.next(now: 3, limit: 2048)?.bytes == 5 + 319 * 3 && map.next(now: 3, limit: 2048)?.wait == 0)
    }

    @Test func walksAndComesBackAfterADropout() {
        let (map, seen) = start()
        map.watch(x: 0, z: 0)
        _ = map.take(now: 0, limit: 2048)
        area(map, 0, 0, Self.packed)
        map.connected(["write": "anyone", "distance": 6], fresh: false)
        #expect(map.set(x: 0, y: 50, z: 0, to: 33) && map.has(x: 0, z: 0)) // what you see stays
        #expect(map.take(now: 1, limit: 2048)?.first == 0x15 && map.next(now: 1, limit: 2048) == nil) // the change waits for its area
        area(map, 0, 0)
        #expect(map.get(x: 0, y: 50, z: 0) == 33 && map.get(x: 0, y: 0, z: 0) == 0)
        #expect(hex(map.take(now: 1, limit: 2048)) == "1600000000320021")
        _ = seen.take()
        map.watch(x: 200, z: 0, distance: 1)
        _ = map.take(now: 2, limit: 2048)
        #expect(seen.take() == ["gone 0 0"] && !map.has(x: 0, z: 0))
        area(map, 0, 0, Self.packed) // on its way when we left
        #expect(seen.take().isEmpty)
        area(map, 12, 0)
        map.connected(["write": "host", "distance": 1], fresh: true)
        #expect(seen.take() == ["area 192 0", "gone 192 0"] && map.hostOnly)
        _ = map.take(now: 3, limit: 2048)
        area(map, 12, 0)
        #expect(!map.set(x: 200, y: 1, z: 0, to: 1))
        seen.host = true
        #expect(map.set(x: 200, y: 1, z: 0, to: 1))
    }
}
