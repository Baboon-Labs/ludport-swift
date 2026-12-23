// A device check app on LudportKit: joins a room, moves three times, waves, answers waves with "wave-reply", and
// logs each step as one "LUDPORT" line on stdout and in the window.
//
// Your game's public key (pk_…, from the Ludport dashboard; it is not a secret): pass --public-key pk_…, set the
// environment variable LUDPORT_PUBLIC_KEY, or replace the placeholder below. Players join with `test: true`, so they
// are left out of the game's metrics.
// Other launch arguments: --base-url URL (default: the hosted service), --room CODE, --name NAME,
// --drop-after SECONDS (simulate one network drop), --forget (forget the saved player first).
// Background/foreground handling is LudportKit's (iOS, visionOS); nothing here.

import LudportKit
import SwiftUI

@main
struct LudportCheckApp: App {
    @StateObject private var model = CheckModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
    }
}

@MainActor
final class CheckModel: ObservableObject {
    static let placeholderKey = "pk_YOUR_GAME_PUBLIC_KEY"

    @Published var lines: [String] = []
    @Published var room: Ludport.Room?
    let publicKey: String
    let baseURL: URL
    let code: String
    let name: String
    let dropAfter: Double?
    private let t0 = Date()
    private var x = 0
    private var started = false

    init() {
        let args = ProcessInfo.processInfo.arguments
        func arg(_ n: String) -> String? { args.firstIndex(of: n).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        #if os(macOS)
        let platform = "macos"
        #else
        let platform = "ios"
        #endif
        publicKey = arg("--public-key") ?? ProcessInfo.processInfo.environment["LUDPORT_PUBLIC_KEY"] ?? Self.placeholderKey
        baseURL = arg("--base-url").flatMap(URL.init(string:)) ?? Ludport.defaultBaseURL
        code = arg("--room") ?? "NATIVE-\(platform.uppercased())-DEMO"
        name = arg("--name") ?? "\(platform)-kit"
        dropAfter = arg("--drop-after").flatMap(Double.init)
        if args.contains("--forget") { Ludport.KeychainPlayerStore().delete(publicKey: publicKey) }
        // Start at launch, not when a view appears: a Mac app relaunched hidden shows no view.
        Task { await self.run() }
    }

    func log(_ s: String) {
        let line = String(format: "[%7.2fs] ", Date().timeIntervalSince(t0)) + s
        print("LUDPORT " + line)
        fflush(stdout)
        lines.append(line)
    }

    func run() async {
        guard !started else { return }
        started = true
        guard publicKey != Self.placeholderKey else {
            log("no public key: pass --public-key pk_… or set LUDPORT_PUBLIC_KEY (your game's public key)")
            return
        }
        let client = Ludport.Client(publicKey: publicKey, baseURL: baseURL, name: name, test: true)
        let savedBefore = Ludport.KeychainPlayerStore().load(publicKey: publicKey)?.id
        log("join room=\(code) saved player=\(savedBefore ?? "none")")
        let t = Date()
        let room: Ludport.Room
        do {
            room = try await client.join(room: code)
        } catch let e as Ludport.MultiplayerError {
            log("join failed \(e.code): \(e.message) fix=\(e.fix) player sees: \(e.playerMessage)")
            return
        } catch {
            log("join failed: \(error)")
            return
        }
        self.room = room
        log(String(format: "joined in %.0fms room=%@ me=%@ (%@) region=%@ players=%d", Date().timeIntervalSince(t) * 1000,
                   room.code, room.myId, room.myId == savedBefore ? "saved" : "NEW", room.region?.id ?? "?", room.players.count))
        room.on { [weak self] event in self?.handle(event) }
        await play()
        if let d = dropAfter {
            try? await Task.sleep(nanoseconds: UInt64(d * 1_000_000_000))
            log("simulating a network drop")
            room.simulateNetworkDrop()
        }
    }

    func handle(_ event: Ludport.RoomEvent) {
        guard let room else { return }
        switch event {
        case .join(let p): log("joined \(p.name) \(p.id)")
        case .leave(let id): log("left \(id)")
        case .host(let id): log("host \(id == room.myId ? "me" : id)")
        case .away(let p): log("away \(p.name)")
        case .back(let p): log("back \(p.name)")
        case .moved(let code, let region): log("moved to \(code) in \(region?.name ?? "-")")
        case .message(let m):
            let from = room.player(m.from)?.name ?? m.from
            log("msg \(m.type) from \(from) data=\(m.data)")
            if m.type == "wave" {
                room.send("wave-reply", data: ["from": .string(name)], to: m.from)
                log("-> wave-reply to \(from)")
            }
        case .error(let e): log("error \(e.code): \(e.message)")
        case .reconnecting(let n): log("reconnecting #\(n) (\(room.connection))")
        case .reconnected(let gap):
            log("reconnected me=\(room.myId) players=\(room.players.count) seatKept=\(gap.seatKept) awayMs=\(gap.awayMs) missed=\(gap.missedEvents)")
            Task { await play() }
        case .closed: log("closed")
        case .state:
            if room.connection == .suspended { log("suspended (app in background)") }
            for p in room.others {
                let xy = "\(p.state["x"]?.description ?? "-"),\(p.state["y"]?.description ?? "-")"
                if seen[p.id] != xy { seen[p.id] = xy; log("state \(p.name): x,y=\(xy)") }
            }
        }
    }

    private var seen: [String: String] = [:]

    func play() async {
        guard let room else { return }
        for _ in 0..<3 {
            x += 10
            room.setMine(["x": .number(Double(x)), "y": .number(Double(x * 2))])
            log("-> set me x=\(x) y=\(x * 2)")
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        room.send("wave", data: ["from": .string(name)])
        log("-> wave (to room)")
    }
}

struct ContentView: View {
    @ObservedObject var model: CheckModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("LudportKit check · \(model.code)").font(.headline)
            if let room = model.room {
                RoomStatus(room: room)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.lines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.system(size: 10, design: .monospaced))
                    }
                }
            }
        }
        .padding()
        .frame(minWidth: 420, minHeight: 360)
    }
}

struct RoomStatus: View {
    @ObservedObject var room: Ludport.Room

    var body: some View {
        VStack(alignment: .leading) {
            Text("\(String(describing: room.connection)) · \(room.players.count) players · host: \(room.isHost ? "me" : room.host)")
                .font(.subheadline).foregroundColor(.secondary)
            ForEach(room.others) { p in
                Text("\(p.name): \(p.state.description)").font(.caption)
            }
        }
    }
}
