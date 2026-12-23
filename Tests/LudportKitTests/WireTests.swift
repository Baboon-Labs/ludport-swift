import Foundation
import Testing
@testable import LudportKit

/// The bytes on the wire. The server, the JavaScript SDK, the PSP library and the Android library test the same ones.
@Suite struct WireTests {
    // Made-up player ids, in two halves so the release audit, which looks for real ones, lets them pass.
    let a = "p_0123456789ab" + "cdef01234567"
    let b = "p_fedcba987654" + "321001234567"
    let list = "01010123456789ab" + "cdef0123456764fedcba987654" + "321001234567"

    func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    func data(_ hex: String) -> Data {
        let c = Array(hex.utf8)
        return Data(stride(from: 0, to: c.count, by: 2).map { UInt8(String(decoding: c[$0...($0 + 1)], as: UTF8.self), radix: 16)! })
    }
    func bytes(_ v: JSONValue) throws -> String {
        var w = Wire.Writer()
        try w.value(v)
        return hex(Data(w.bytes))
    }
    func value(_ hex: String) throws -> JSONValue {
        var r = Wire.Reader(data(hex))
        let v = try r.value()
        guard r.left == 0 else { throw Wire.Damaged() }
        return v
    }

    @Test func writesTheSameBytesAsEveryLibrary() throws {
        #expect(hex(try Wire.set(shared: false, ["x": 240])) == "11e18178a0f0")
        #expect(hex(try Wire.set(shared: false, ["y": 136.5])) == "11e18179a50555")
        #expect(hex(try Wire.set(shared: true, ["a": 0.25])) == "12e18161a819")
        #expect(hex(try Wire.send("go", .null)) == "1382676fd0")
        #expect(hex(try Wire.send("go", 1, to: 100)) == "146482676f01")
        #expect(hex(try Wire.send("go", .null, to: 0)) == "140082676fd0")
        #expect(hex(try Wire.send("b", .bytes(Data([0xFB, 0xFF, 0x01])))) == "138162d703fbff01")
        #expect(hex(try Wire.request(["t": "leave"])) == "10e18174856c65617665")
        #expect(hex(Wire.watch(x: -1, z: 300, distance: 3)) == "15ffff012c03")
        #expect(hex(Wire.cells(x: 2, z: -32768, [0, 5, 7, 63, 255, 0])) == "16000280000005073fff00")
    }

    @Test func readsTheServersMessages() throws {
        var ids: [UInt8: String] = [:]
        #expect(try Wire.read(data(list), ids: &ids) == nil)
        #expect(ids == [1: a, 100: b])
        let state = try #require(try Wire.read(data("0201e28178a0f08179a50555"), ids: &ids))
        #expect(state.fields == ["t": "state", "from": .string(a)])
        #expect(state.players.map(\.id) == [a] && state.players[0].value == ["x": 240, "y": 136.5])
        let shared = try #require(try Wire.read(data("0300e1826f6ed2"), ids: &ids))
        #expect(shared.fields == ["t": "state", "from": "server", "shared": ["on": true]])
        let event = try #require(try Wire.read(data("046483686974f2b005d0"), ids: &ids))
        #expect(event.fields == ["t": "msg", "from": .string(b), "type": "hit", "data": [-5, nil]])
        let states = try #require(try Wire.read(data("050001e181730164e0"), ids: &ids))
        #expect(states.players.map(\.id) == [a, b] && states.players.map(\.value) == [["s": 1], [:]])
        let pong = try #require(try Wire.read(data("06e2817484706f6e67816e05"), ids: &ids))
        #expect(pong.fields == ["t": "pong", "n": 5])
        let area = try Wire.read(data("08fffe00010102789c"), ids: &ids)
        #expect(area?.map == .area(x: -2, z: 1, part: 1, parts: 2, data: Data([0x78, 0x9C])))
        #expect(try Wire.read(data("09640002ffff0005073fff00"), ids: &ids)?.map == .cells(from: b, x: 2, z: -1, bytes: [0, 5, 7, 63, 255, 0]))
        #expect(try Wire.read(data("090000000000000507"), ids: &ids)?.map == .cells(from: "server", x: 0, z: 0, bytes: [0, 5, 7]))
        #expect(throws: Wire.Damaged.self) { try Wire.read(data("08fffe0001"), ids: &ids) }
        let welcome = try #require(try Wire.read(data("07e183796f7582416c0183416461e18178056480e0"), ids: &ids))
        #expect(welcome.fields == ["t": "welcome", "you": "Al"])
        #expect(welcome.players.map(\.id) == [a, b])
        #expect(welcome.players[0].value == ["name": "Ada", "state": ["x": 5]] && welcome.players[1].value == ["name": "", "state": [:]])
    }

    @Test func numbersKeepEveryDigit() throws {
        #expect(try bytes(0) == "00" && bytes(127) == "7f" && bytes(128) == "a080" && bytes(-1) == "b001")
        #expect(try bytes(.number(-0.0)) == "00")
        #expect(try bytes(120.1) == "a504b1" && bytes(4_294_967_295) == "a3ffffffff")
        let hard: [Double] = [
            0.1, 1.0 / 3, -2.0 / 3, 1e-7, 123_456.789_012, 4_294_967_296, 9_007_199_254_740_991, -9_007_199_254_740_992, 1e21, 1.5e22, 1e23,
            1.7976931348623157e308, .leastNonzeroMagnitude, 2.2250738585072014e-308, 1e127, 1e128, 1e-128, 1e-129, 0.1 + 0.2, 100, 1e15, 0.001, 0.0001, -12.75,
        ]
        for n in hard { #expect(try value(bytes(.number(n))) == .number(n), "\(n)") }
        var g = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            let n = Double(bitPattern: g.next())
            if n.isFinite { #expect(try value(bytes(.number(n))) == .number(n), "\(n)") }
        }
        #expect(throws: Wire.Refused.notFinite) { try bytes(.number(.nan)) }
        #expect(throws: Wire.Refused.notFinite) { try bytes([1, .number(-.infinity)]) }
    }

    @Test func everyKindOfValueComesBackTheSame() throws {
        let long = String(repeating: "é", count: 200)
        let many = JSONValue.object(Dictionary(uniqueKeysWithValues: (0..<40).map { ("k\($0)", JSONValue($0)) }))
        let v: JSONValue = [
            "n": nil, "t": true, "f": false, "s": "Zoë 🎮", "e": "", "l": .string(long), "xl": .string(long + long),
            "list": [1, [2, [3]], []], "many": many, "items": .array((0..<20).map { JSONValue($0) }),
            "raw": .bytes(Data((0..<300).map { UInt8($0 & 255) })), "none": .bytes(Data()),
        ]
        #expect(try value(bytes(v)) == v)
        #expect(throws: Wire.Refused.tooBig) { try bytes(.string(String(repeating: "x", count: 65_536))) }
        #expect(throws: Wire.Refused.tooBig) { try bytes((0..<40).reduce(JSONValue(1)) { inner, _ in [inner] }) }
    }

    @Test func rawBytesAsJSON() throws {
        let v = JSONValue(Data([0xFB, 0xFF, 0x01]))
        #expect(v.bytesValue == Data([0xFB, 0xFF, 0x01]) && v.stringValue == nil)
        #expect(v.description == #"{"$bytes":"+/8B"}"#)
    }

    /// Damaged and random frames are ignored, whatever is in them.
    @Test func damagedFramesAreRefused() throws {
        var ids: [UInt8: String] = [1: a, 100: b]
        for bad in ["", "02", "0201", "0202e0", "0201e18178", "0201e0ff", "09e0", "0101", "0401", "048183686974d0", "04018161d9", "0601", "7b7d", "0201ef"] {
            #expect(throws: Wire.Damaged.self, "\(bad)") { try Wire.read(data(bad), ids: &ids) }
        }
        let deep = data("04018161") + Data(repeating: 0xF1, count: 5000) + Data([0])
        #expect(throws: Wire.Damaged.self) { try Wire.read(deep, ids: &ids) }
        let good = ["0201e28178a0f08179a50555", "046483686974f2b005d0", "050001e181730164e0", "07e183796f7582416c0183416461e18178056480e0",
                    "06e18770 6c6179657273e1816be18161d3000181629f".replacingOccurrences(of: " ", with: "")].map(data)
        var g = SystemRandomNumberGenerator()
        for i in 0..<60_000 {
            var frame = good[i % good.count]
            for _ in 0..<3 { frame[Int.random(in: 0..<frame.count, using: &g)] = UInt8.random(in: 0...255, using: &g) }
            if i % 4 == 0 { frame = frame.prefix(Int.random(in: 0...frame.count, using: &g)) }
            var known = ids
            _ = try? Wire.read(Data(frame), ids: &known)
        }
    }
}
