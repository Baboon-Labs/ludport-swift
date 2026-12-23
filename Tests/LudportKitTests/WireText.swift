import Foundation
@testable import LudportKit

/// For the tests: messages written as readable JSON text, and the bytes a room really sends and receives.
enum WireText {
    /// The server's frame for a message in JSON text, as a whole. Its players keep the order of the text.
    static func server(_ json: String) -> Data {
        guard let fields = (try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))?.objectValue else {
            return Data(json.utf8) // not a message: the room must ignore it
        }
        var w = Wire.Writer()
        let players = keyOrder(ofMember: "players", in: json)
        w.bytes = [Wire.Op.message, 0xE0 | UInt8(fields.count)]
        for (key, value) in fields {
            guard key == "players", let object = value.objectValue else {
                try! w.pair(key, value)
                continue
            }
            try! w.string(key)
            w.bytes += [0xD3, UInt8(players.count >> 8), UInt8(players.count & 0xFF)]
            for id in players { try! w.pair(id, object[id]!) }
        }
        return Data(w.bytes)
    }

    /// What a room sent, in the shape of the JSON messages: `{"t":"set","scope":"me","patch":…}`.
    static func client(_ frame: Data) -> JSONValue {
        var r = Wire.Reader(frame)
        guard let op = try? r.byte() else { return .null }
        do {
            switch op {
            case Wire.Op.request: return .object(try r.object())
            case Wire.Op.setMe: return ["t": "set", "scope": "me", "patch": .object(try r.object())]
            case Wire.Op.setShared: return ["t": "set", "scope": "shared", "patch": .object(try r.object())]
            case Wire.Op.send: return ["t": "send", "type": .string(try r.string()), "data": try r.value()]
            case Wire.Op.sendTo:
                let to = Double(try r.byte())
                return ["t": "send", "to": .number(to), "type": .string(try r.string()), "data": try r.value()]
            default: return .null
            }
        } catch {
            return .null
        }
    }

    /// The keys of the object held by the top-level member `member` of the JSON object in `text`, in the order they
    /// appear there. Swift dictionaries keep no order.
    static func keyOrder(ofMember member: String, in text: String) -> [String] {
        let b = Array(text.utf8)
        var i = 0
        var stack: [Bool] = [] // true: object, false: array
        var expectKey = false
        var topKey: String?
        var target = false // inside the member's object
        var keys: [String] = []
        while i < b.count {
            switch b[i] {
            case UInt8(ascii: "\""):
                var j = i + 1
                var escaped = false
                while j < b.count, b[j] != UInt8(ascii: "\"") {
                    if b[j] == UInt8(ascii: "\\") { escaped = true; j += 1 }
                    j += 1
                }
                guard j < b.count else { return keys }
                if stack.last == true, expectKey {
                    let raw = Array(b[i...j])
                    let key = escaped
                        ? ((try? JSONDecoder().decode(String.self, from: Data(raw))) ?? "")
                        : String(decoding: raw.dropFirst().dropLast(), as: UTF8.self)
                    if stack.count == 1 { topKey = key }
                    if stack.count == 2, target { keys.append(key) }
                }
                i = j
            case UInt8(ascii: "{"):
                if stack.count == 1, topKey == member { target = true }
                stack.append(true)
                expectKey = true
            case UInt8(ascii: "["):
                stack.append(false)
                expectKey = false
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                guard !stack.isEmpty else { return keys }
                stack.removeLast()
                if target, stack.count == 1 { return keys }
                expectKey = false
            case UInt8(ascii: ","):
                expectKey = stack.last == true
            case UInt8(ascii: ":"):
                expectKey = false
            default:
                break
            }
            i += 1
        }
        return keys
    }
}
