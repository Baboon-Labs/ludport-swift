// The README's quick start, compiled with the tests. ReadmeTests checks the README still shows exactly this.
import LudportKit
import SwiftUI // ObservableObject, @Published, CGPoint

@MainActor
final class Game: ObservableObject {
    let client = Ludport.Client(publicKey: "pk_...", name: "Ada")   // public keys are not secrets
    @Published var room: Ludport.Room?

    func start() async {
        do {
            let room = try await client.join(room: "FRIENDS", updateHz: 10)
            room.onMessage { msg in
                if msg.type == "hit" { print("hit by", msg.from, msg.data["damage"]?.intValue ?? 0) }
            }
            room.onJoin { player in print(player.name, "joined") }
            self.room = room
        } catch let e as Ludport.MultiplayerError {
            print(e.playerMessage)        // show this to players
            print(e.message, e.fix)       // this is for you
        } catch {}                        // CancellationError: the task joining was cancelled
    }

    func moved(to p: CGPoint) {
        room?.setMine(["x": .number(p.x), "y": .number(p.y)])   // only changed keys are sent
    }

    func hit(_ id: String) {
        room?.send("hit", data: ["damage": 3], to: id)
    }
}
