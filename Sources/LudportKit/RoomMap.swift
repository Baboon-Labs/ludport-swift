import Compression
import Foundation

extension Ludport {
    /// A part of the map: 16 x 16 cells, 64 high.
    public struct MapArea: Sendable, Equatable {
        /// The lowest corner, in cells: multiples of 16.
        public let x: Int
        public let z: Int
        /// The cell at `x + a`, `y`, `z + b` is `cells[y * 256 + b * 16 + a]`.
        public internal(set) var cells: [UInt8]
    }

    /// A cell that somebody else changed.
    public struct MapCell: Sendable, Equatable {
        public let x: Int
        public let y: Int
        public let z: Int
        public let value: UInt8
        /// Who changed it (a player's id), or "server" when a change of yours was taken back.
        public let from: String
    }

    /// A big world that players build together: blocks, tiles, terrain. It is `room.map` in games with the setting `map`. One
    /// number from 0 to 255 per cell, 64 cells high and as wide as players build. You have the part around you, in areas of
    /// 16 x 16 cells, and Ludport keeps the rest, also between sessions in a kept world. All coordinates are whole cells.
    ///
    ///     map.onArea { area in buildMesh(area) }
    ///     map.onAreaGone { x, z in removeMesh(x, z) }
    ///     map.onCell { cell in rebuildMesh(at: cell.x, cell.z) }
    ///     map.watch(x: playerX, z: playerZ)          // as the player moves
    ///     map.set(x: 3, y: 10, z: -7, to: stone)     // for everyone; you see it at once, so draw it yourself
    ///
    /// 0 means that nobody changed the cell. Make the ground from a fixed seed on every device and put only what players
    /// change in the map, with a number of your own for "dug away". When the map is full or only the host may build, the
    /// change is taken back (`onCell`), and `room.onError` says why (MAP_FULL, MAP_NOT_ALLOWED).
    @MainActor
    public final class RoomMap {
        public nonisolated static let height = 64
        nonisolated static let areaCells = 16 * 16 * height
        /// Bytes before the cells in a message, and bytes per cell.
        private nonisolated static let headerBytes = 5
        private nonisolated static let cellBytes = 3
        /// Changes made within this many seconds go out together.
        private nonisolated static let together = 0.05

        struct Spot: Hashable { let x, z: Int }
        struct View: Equatable {
            let x, z, distance: Int
            /// One more than asked for is kept, so walking to and fro over a border loads nothing again.
            func holds(_ s: Spot) -> Bool { max(abs(s.x - x), abs(s.z - z)) <= distance + 1 }
        }

        /// Only the room's host may change the map.
        public private(set) var hostOnly = false
        /// The most areas you can see each way.
        public private(set) var maxDistance = 0
        /// The parts of the map you have now.
        public var areas: [MapArea] { Array(loaded.values) }

        private var loaded: [Spot: MapArea] = [:]
        /// Areas that came on this connection: the server takes changes to them and sends those of others.
        private var current: Set<Spot> = []
        /// Changes that aren't sent yet: value by cell.
        private var unsent: [Spot: [Int: UInt8]] = [:]
        private var wanted: View?
        /// The view the server knows.
        private var told: View?
        private var parts = Data()
        private var sentAt = -Double.infinity

        private let isHost: () -> Bool
        /// There is something to send.
        private let changed: () -> Void
        private var areaHandlers: [UUID: @MainActor (MapArea) -> Void] = [:]
        private var goneHandlers: [UUID: @MainActor (Int, Int) -> Void] = [:]
        private var cellHandlers: [UUID: @MainActor (MapCell) -> Void] = [:]

        init(isHost: @escaping () -> Bool, changed: @escaping () -> Void) {
            self.isHost = isHost
            self.changed = changed
        }

        /// Called when a part of the map is here, or here again after a dropout.
        @discardableResult
        public func onArea(_ fn: @escaping @MainActor (MapArea) -> Void) -> Subscription {
            let id = UUID()
            areaHandlers[id] = fn
            return Subscription { [weak self] in self?.areaHandlers[id] = nil }
        }

        /// Called with the x and z of an area that you walked away from, or that belongs to the room you left.
        @discardableResult
        public func onAreaGone(_ fn: @escaping @MainActor (_ x: Int, _ z: Int) -> Void) -> Subscription {
            let id = UUID()
            goneHandlers[id] = fn
            return Subscription { [weak self] in self?.goneHandlers[id] = nil }
        }

        /// Called when somebody else changed a cell, or the server took a change of yours back.
        @discardableResult
        public func onCell(_ fn: @escaping @MainActor (MapCell) -> Void) -> Subscription {
            let id = UUID()
            cellHandlers[id] = fn
            return Subscription { [weak self] in self?.cellHandlers[id] = nil }
        }

        /// The number in a cell; also 0 in a part you don't have, see `has`.
        public func get(x: Int, y: Int, z: Int) -> UInt8 {
            guard (0..<Self.height).contains(y) else { return 0 }
            return loaded[Self.spot(x, z)]?.cells[Self.index(x, y, z)] ?? 0
        }

        /// True when you have the part of the map with this cell.
        public func has(x: Int, z: Int) -> Bool { loaded[Self.spot(x, z)] != nil }

        /// Changes a cell for everyone. When two players change one cell, the change that reaches the server last counts for
        /// both. False: you don't have this part of the map, only the host may build, or y is out of range.
        @discardableResult
        public func set(x: Int, y: Int, z: Int, to value: UInt8) -> Bool {
            let spot = Self.spot(x, z)
            guard (0..<Self.height).contains(y), !hostOnly || isHost(), let area = loaded[spot] else { return false }
            let cell = Self.index(x, y, z)
            if area.cells[cell] == value { return true }
            loaded[spot]?.cells[cell] = value
            unsent[spot, default: [:]][cell] = value
            changed()
            return true
        }

        /// Where the player is, and how many areas to see each way. Call it as often as you like: it is sent only when the
        /// player comes into another area.
        public func watch(x: Int, z: Int, distance: Int = 2) {
            let spot = Self.spot(x, z)
            wanted = View(x: spot.x, z: spot.z, distance: max(0, min(distance, maxDistance)))
            if wanted != told { changed() }
        }

        private nonisolated static func spot(_ x: Int, _ z: Int) -> Spot { Spot(x: x >> 4, z: z >> 4) }
        private nonisolated static func index(_ x: Int, _ y: Int, _ z: Int) -> Int { y * 256 + (z & 15) * 16 + (x & 15) }

        // MARK: called by the room

        /// A new connection to the same room, or (`fresh`) to another one.
        func connected(_ settings: JSONObject, fresh: Bool) {
            hostOnly = settings["write"] == "host"
            maxDistance = settings["distance"]?.intValue ?? 0
            told = nil
            parts = Data()
            current = []
            if fresh {
                let before = loaded.keys
                loaded = [:]
                unsent = [:]
                for spot in before { gone(spot) }
            }
            if let w = wanted { wanted = View(x: w.x, z: w.z, distance: min(w.distance, maxDistance)) }
            changed()
        }

        /// How large the next message is and how many seconds it should wait, or nil when there is nothing to send.
        func next(now: Double, limit: Int) -> (bytes: Int, wait: Double)? {
            if let spot = nextChanges, let changes = unsent[spot] {
                let count = min(changes.count, (limit - Self.headerBytes) / Self.cellBytes)
                return (Self.headerBytes + count * Self.cellBytes, max(0, sentAt + Self.together - now))
            }
            return wanted != nil && wanted != told ? (Self.headerBytes + 1, 0) : nil
        }

        /// The next message. Changes go first, because the server lets go of their area with a new view.
        func take(now: Double, limit: Int) -> Data? {
            guard let spot = nextChanges, let changes = unsent[spot] else {
                guard let view = wanted, view != told else { return nil }
                told = view
                for s in loaded.keys where !view.holds(s) {
                    loaded[s] = nil
                    unsent[s] = nil
                    current.remove(s)
                    gone(s)
                }
                return Wire.watch(x: view.x, z: view.z, distance: view.distance)
            }
            var cells: [UInt8] = []
            for (cell, value) in changes.prefix((limit - Self.headerBytes) / Self.cellBytes) {
                cells += [UInt8(cell >> 8), UInt8(cell & 255), value]
                unsent[spot]?[cell] = nil
            }
            if unsent[spot]?.isEmpty == true { unsent[spot] = nil }
            // What didn't fit goes out right after this.
            if nextChanges == nil { sentAt = now }
            return Wire.cells(x: spot.x, z: spot.z, cells)
        }

        /// An area with changes to send. Areas from before a dropout wait until they are here again.
        private var nextChanges: Spot? { unsent.keys.first { current.contains($0) } }

        func receive(_ message: Wire.MapMessage) {
            switch message {
            case .cells(let from, let x, let z, let bytes):
                let spot = Spot(x: x, z: z)
                guard current.contains(spot) else { return }
                for i in stride(from: 0, to: bytes.count - 2, by: Self.cellBytes) {
                    let cell = Int(bytes[i]) << 8 | Int(bytes[i + 1])
                    let value = bytes[i + 2]
                    // A newer change of your own is still on its way there and will count.
                    guard cell < Self.areaCells, let old = loaded[spot]?.cells[cell], old != value, unsent[spot]?[cell] == nil else { continue }
                    loaded[spot]?.cells[cell] = value
                    let change = MapCell(x: x * 16 + (cell & 15), y: cell >> 8, z: z * 16 + (cell >> 4 & 15), value: value, from: from)
                    for fn in Array(cellHandlers.values) { fn(change) }
                }
            case .area(let x, let z, let part, let count, let data):
                if part == 0 { parts = Data() }
                parts += data
                guard part + 1 >= count else { return }
                let packed = parts
                parts = Data()
                let spot = Spot(x: x, z: z)
                // One that you walked away from while it was on its way: the server doesn't send its changes any more.
                guard let told, told.holds(spot), var cells = Self.unpack(packed) else { return }
                for (cell, value) in unsent[spot] ?? [:] { cells[cell] = value }
                let area = MapArea(x: x * 16, z: z * 16, cells: cells)
                loaded[spot] = area
                current.insert(spot)
                if unsent[spot] != nil { changed() }
                for fn in Array(areaHandlers.values) { fn(area) }
            }
        }

        private func gone(_ spot: Spot) {
            for fn in Array(goneHandlers.values) { fn(spot.x * 16, spot.z * 16) }
        }

        /// The cells of an area from zlib's form, all 0 for no bytes. nil when the data is damaged.
        nonisolated static func unpack(_ packed: Data) -> [UInt8]? {
            if packed.isEmpty { return [UInt8](repeating: 0, count: areaCells) }
            guard packed.count > 2 else { return nil }
            // Apple's decoder takes the data without zlib's two bytes in front. One byte more shows what is too long.
            let source = [UInt8](packed.dropFirst(2))
            var cells = [UInt8](repeating: 0, count: areaCells + 1)
            let count = compression_decode_buffer(&cells, cells.count, source, source.count, nil, COMPRESSION_ZLIB)
            guard count == areaCells else { return nil }
            cells.removeLast()
            return cells
        }
    }
}
