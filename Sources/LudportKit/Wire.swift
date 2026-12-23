import Foundation

/// Room messages in bytes: protocol version 2 (https://docs.ludport.com/sdk/message-format/). Every frame is
/// one message. Its first byte says which kind, and the values follow in a compact form. Numbers are stored as decimal
/// digits, so 120.1 stays 120.1 for every player in the room.
enum Wire {
    /// First byte of each frame.
    enum Op {
        static let numbers: UInt8 = 0x01
        static let state: UInt8 = 0x02
        static let shared: UInt8 = 0x03
        static let event: UInt8 = 0x04
        static let states: UInt8 = 0x05
        static let message: UInt8 = 0x06
        static let welcome: UInt8 = 0x07
        static let area: UInt8 = 0x08
        static let changed: UInt8 = 0x09
        static let request: UInt8 = 0x10
        static let setMe: UInt8 = 0x11
        static let setShared: UInt8 = 0x12
        static let send: UInt8 = 0x13
        static let sendTo: UInt8 = 0x14
        static let watch: UInt8 = 0x15
        static let cells: UInt8 = 0x16
    }

    /// Why a value can't be sent.
    enum Refused: Error {
        /// NaN or infinity.
        case notFinite
        /// A text of more than 65,535 bytes, more than 65,535 items in one list, or lists nested too deep.
        case tooBig
    }

    /// A frame that isn't one of these messages. The room ignores it.
    struct Damaged: Error {}

    /// State may nest 24 levels, and a welcome puts it a few levels down.
    static let maxDepth = 32

    // MARK: this library's messages

    /// A message as a whole: hello, leave, and an event to a player without a number.
    static func request(_ message: JSONObject) throws -> Data {
        try frame(Op.request) { try $0.object(message) }
    }

    static func set(shared: Bool, _ patch: JSONObject) throws -> Data {
        try frame(shared ? Op.setShared : Op.setMe) { try $0.object(patch) }
    }

    /// `to`: the number of the player who gets it, 0 for the room's host, nil for everyone else.
    static func send(_ type: String, _ data: JSONValue, to: UInt8? = nil) throws -> Data {
        try frame(to == nil ? Op.send : Op.sendTo) { w in
            if let to { w.bytes.append(to) }
            try w.string(type)
            try w.value(data)
        }
    }

    /// The part of the room's map around you: area x, area z and how many areas to see each way.
    static func watch(x: Int, z: Int, distance: Int) -> Data { Data([Op.watch] + pair(x) + pair(z) + [UInt8(clamping: distance)]) }

    /// Changes to one area of the map, three bytes for each cell: its number in the area (two) and its value.
    static func cells(x: Int, z: Int, _ changes: [UInt8]) -> Data { Data([Op.cells] + pair(x) + pair(z) + changes) }

    private static func pair(_ n: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)] }

    private static func frame(_ op: UInt8, _ write: (inout Writer) throws -> Void) throws -> Data {
        var w = Writer()
        w.bytes.append(op)
        try write(&w)
        return Data(w.bytes)
    }

    // MARK: the server's messages

    /// One message from the server, with ids in place of numbers.
    struct Incoming {
        /// The message as an object, with its type as "t". Its players are in `players` instead.
        var fields: JSONObject
        /// Players in the server's order: `{name, state}` in a welcome, what changed in "state".
        var players: [(id: String, value: JSONObject)] = []
        /// What a message about the room's map says; its type is "map" then.
        var map: MapMessage?
    }

    /// x and z count areas, not cells.
    enum MapMessage: Equatable {
        /// A part of an area, packed by zlib when all parts are together.
        case area(x: Int, z: Int, part: Int, parts: Int, data: Data)
        case cells(from: String, x: Int, z: Int, bytes: [UInt8])
    }

    /// Reads a server's frame. `ids` (id by player number) is kept up to date from the server's list; nil for that list.
    static func read(_ frame: Data, ids: inout [UInt8: String]) throws -> Incoming? {
        var r = Reader(frame)
        let op = try r.byte()
        var m: Incoming
        switch op {
        case Op.numbers:
            while r.left > 0 {
                let number = try r.byte()
                ids[number] = try r.id()
            }
            return nil
        case Op.message:
            m = try r.message()
        case Op.welcome:
            m = Incoming(fields: try r.object())
            m.fields["t"] = "welcome"
            while r.left > 0 {
                let id = try r.player(ids)
                m.players.append((id, ["name": .string(try r.string()), "state": .object(try r.object())]))
            }
        case Op.state, Op.shared, Op.event, Op.states:
            let from = try r.player(ids)
            m = Incoming(fields: ["t": op == Op.event ? "msg" : "state", "from": .string(from)])
            switch op {
            case Op.state: m.players = [(from, try r.object())]
            case Op.shared: m.fields["shared"] = .object(try r.object())
            case Op.event:
                m.fields["type"] = .string(try r.string())
                m.fields["data"] = try r.value()
            default:
                while r.left > 0 { m.players.append((try r.player(ids), try r.object())) }
            }
        case Op.area:
            m = Incoming(fields: ["t": "map"])
            m.map = .area(x: try r.i16(), z: try r.i16(), part: Int(try r.byte()), parts: Int(try r.byte()), data: Data(try r.rest()))
        case Op.changed:
            m = Incoming(fields: ["t": "map"])
            m.map = .cells(from: try r.player(ids), x: try r.i16(), z: try r.i16(), bytes: Array(try r.rest()))
        default:
            throw Damaged()
        }
        guard r.left == 0 else { throw Damaged() }
        return m
    }

    // MARK: writing

    struct Writer {
        var bytes: [UInt8] = []

        private mutating func u16(_ n: Int) {
            bytes.append(UInt8(n >> 8))
            bytes.append(UInt8(n & 0xFF))
        }

        mutating func string(_ s: String) throws {
            let b = Array(s.utf8)
            if b.count < 32 {
                bytes.append(0x80 | UInt8(b.count))
            } else if b.count < 256 {
                bytes.append(0xD5)
                bytes.append(UInt8(b.count))
            } else {
                guard b.count < 65_536 else { throw Refused.tooBig }
                bytes.append(0xD6)
                u16(b.count)
            }
            bytes += b
        }

        private mutating func raw(_ d: Data) throws {
            if d.count < 256 {
                bytes.append(0xD7)
                bytes.append(UInt8(d.count))
            } else {
                guard d.count < 65_536 else { throw Refused.tooBig }
                bytes.append(0xD8)
                u16(d.count)
            }
            bytes += d
        }

        mutating func number(_ n: Double) throws {
            guard n.isFinite else { throw Refused.notFinite }
            let negative = n < 0
            let abs = n.magnitude
            if !negative, abs < 128, abs == abs.rounded(.down) { return bytes.append(UInt8(abs)) }
            // Up to three decimals and a value that fits 32 bits without the point: 2 to 5 bytes.
            var power = 1.0
            for scale: UInt8 in 0..<4 {
                let digits = (abs * power).rounded()
                if digits > 4_294_967_295 { break }
                if digits / power == abs {
                    digitsOf(UInt64(digits), tag: 0xA0 | (negative ? 0x10 : 0) | (scale << 2))
                    return
                }
                power *= 10
            }
            // Every digit that tells this number apart from its neighbours, as one whole number and the place of the point.
            let text = "\(abs)".lowercased().split(separator: "e")
            let mantissa = text[0].split(separator: ".", omittingEmptySubsequences: false)
            let fraction = mantissa.count > 1 ? mantissa[1] : ""
            var digits = Substring(mantissa[0] + fraction)
            var scale = fraction.count - (text.count > 1 ? Int(text[1]) ?? 0 : 0)
            while digits.last == "0" {
                digits.removeLast()
                scale -= 1
            }
            guard let whole = UInt64(digits), (-128...127).contains(scale) else {
                bytes.append(0xD9)
                for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: n.bitPattern >> UInt64(shift))) }
                return
            }
            digitsOf(whole, tag: 0xC0 | (negative ? 0x08 : 0), scale: UInt8(bitPattern: Int8(scale)))
        }

        private mutating func digitsOf(_ n: UInt64, tag: UInt8, scale: UInt8? = nil) {
            let size = max(1, (64 - n.leadingZeroBitCount + 7) / 8)
            bytes.append(tag | UInt8(size - 1))
            if let scale { bytes.append(scale) }
            for i in stride(from: size - 1, through: 0, by: -1) { bytes.append(UInt8(truncatingIfNeeded: n >> UInt64(8 * i))) }
        }

        private mutating func count(_ n: Int, small: UInt8, large: UInt8) throws {
            if n < 16 { return bytes.append(small | UInt8(n)) }
            guard n < 65_536 else { throw Refused.tooBig }
            bytes.append(large)
            u16(n)
        }

        mutating func object(_ o: JSONObject, depth: Int = 0) throws {
            try count(o.count, small: 0xE0, large: 0xD3)
            for (key, value) in o { try pair(key, value, depth: depth) }
        }

        mutating func pair(_ key: String, _ value: JSONValue, depth: Int = 0) throws {
            try string(key)
            try self.value(value, depth: depth + 1)
        }

        mutating func value(_ v: JSONValue, depth: Int = 0) throws {
            guard depth <= Wire.maxDepth else { throw Refused.tooBig }
            switch v {
            case .null: bytes.append(0xD0)
            case .bool(let b): bytes.append(b ? 0xD2 : 0xD1)
            case .number(let n): try number(n)
            case .string(let s): try string(s)
            case .bytes(let d): try raw(d)
            case .array(let a):
                try count(a.count, small: 0xF0, large: 0xD4)
                for item in a { try value(item, depth: depth + 1) }
            case .object(let o): try object(o, depth: depth)
            }
        }
    }

    // MARK: reading

    /// Every length is checked against what is left before anything is made of it.
    struct Reader {
        /// 1 to 10^22: the powers of ten a Double holds exactly.
        private static let powers: [Double] = (0...22).map { Double("1e\($0)")! }
        private let b: [UInt8]
        private var at = 0

        init(_ frame: Data) { b = [UInt8](frame) }

        var left: Int { b.count - at }

        mutating func byte() throws -> UInt8 {
            guard at < b.count else { throw Damaged() }
            at += 1
            return b[at - 1]
        }

        private mutating func u16() throws -> Int { Int(try byte()) << 8 | Int(try byte()) }

        mutating func i16() throws -> Int { Int(Int16(truncatingIfNeeded: try u16())) }

        mutating func rest() throws -> ArraySlice<UInt8> { try take(left) }

        private mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard n <= left else { throw Damaged() }
            at += n
            return b[(at - n)..<at]
        }

        mutating func id() throws -> String {
            let hex = Array("0123456789abcdef".utf8)
            return "p_" + String(decoding: try take(12).flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }, as: UTF8.self)
        }

        /// The player behind the next number; 0 is the server.
        mutating func player(_ ids: [UInt8: String]) throws -> String {
            let number = try byte()
            if number == 0 { return "server" }
            guard let id = ids[number] else { throw Damaged() }
            return id
        }

        private mutating func text(_ tag: UInt8) throws -> String? {
            let n: Int
            switch tag {
            case 0x80..<0xA0: n = Int(tag & 0x1F)
            case 0xD5: n = Int(try byte())
            case 0xD6: n = try u16()
            default: return nil
            }
            return String(decoding: try take(n), as: UTF8.self)
        }

        mutating func string() throws -> String {
            guard let s = try text(byte()) else { throw Damaged() }
            return s
        }

        private mutating func number(size: Int, scale: Int, negative: Bool) throws -> JSONValue {
            let whole = try take(size).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            var n: Double
            if whole <= 9_007_199_254_740_991, (0...22).contains(scale) {
                // Both sides are exact, so one division gives the closest Double, the same as reading the decimal text.
                n = Double(whole) / Self.powers[scale]
            } else {
                n = Double("\(whole)e\(-scale)") ?? 0
            }
            if negative, n != 0 { n = -n }
            return n.isFinite ? .number(n) : .null
        }

        /// How many pairs the object that starts here has.
        private mutating func objectCount(_ tag: UInt8) throws -> Int {
            let n: Int
            switch tag {
            case 0xE0..<0xF0: n = Int(tag & 0x0F)
            case 0xD3: n = try u16()
            default: throw Damaged()
            }
            guard n * 2 <= left else { throw Damaged() }
            return n
        }

        mutating func object() throws -> JSONObject { try pairs(objectCount(byte()), depth: 0) }

        private mutating func pairs(_ n: Int, depth: Int) throws -> JSONObject {
            var out = JSONObject(minimumCapacity: n)
            for _ in 0..<n {
                let key = try string()
                out[key] = try value(depth: depth + 1)
            }
            return out
        }

        /// A message as a whole. A dictionary has no order, so its players are read into a list.
        mutating func message() throws -> Incoming {
            var m = Incoming(fields: [:])
            for _ in 0..<(try objectCount(byte())) {
                let key = try string()
                guard key == "players" else {
                    m.fields[key] = try value(depth: 1)
                    continue
                }
                for _ in 0..<(try objectCount(byte())) {
                    let id = try string()
                    guard let value = try value(depth: 2).objectValue else { throw Damaged() }
                    m.players.append((id, value))
                }
            }
            return m
        }

        mutating func value(depth: Int = 0) throws -> JSONValue {
            guard depth <= Wire.maxDepth else { throw Damaged() }
            let tag = try byte()
            if tag < 0x80 { return .number(Double(tag)) }
            if let s = try text(tag) { return .string(s) }
            switch tag {
            case 0xA0..<0xC0:
                return try number(size: Int(tag & 3) + 1, scale: Int(tag >> 2 & 3), negative: tag & 0x10 != 0)
            case 0xC0..<0xD0:
                let scale = Int(Int8(bitPattern: try byte()))
                return try number(size: Int(tag & 7) + 1, scale: scale, negative: tag & 8 != 0)
            case 0xD0: return .null
            case 0xD1: return .bool(false)
            case 0xD2: return .bool(true)
            case 0xD7: return .bytes(Data(try take(Int(byte()))))
            case 0xD8: return .bytes(Data(try take(u16())))
            case 0xD9:
                let n = Double(bitPattern: try take(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
                return n.isFinite ? .number(n) : .null
            case 0xD3, 0xE0..<0xF0: return .object(try pairs(objectCount(tag), depth: depth))
            case 0xD4, 0xF0...0xFF:
                let n = tag == 0xD4 ? try u16() : Int(tag & 0x0F)
                guard n <= left else { throw Damaged() }
                var out: [JSONValue] = []
                out.reserveCapacity(n)
                for _ in 0..<n { out.append(try value(depth: depth + 1)) }
                return .array(out)
            default: throw Damaged()
            }
        }
    }
}
