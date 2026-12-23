# LudportKit: Ludport multiplayer for Swift

Online multiplayer for iOS, iPadOS, macOS and visionOS apps (Swift, SwiftUI, SpriteKit, Metal). Rooms, players,
shared state and events, the same as the [JavaScript SDK](https://docs.ludport.com/sdk/room-api/), with no dependencies
beyond the system frameworks (`URLSession`, `URLSessionWebSocketTask`, Security). Documentation:
[docs.ludport.com](https://docs.ludport.com/sdk/native/).

**Status: experimental, 0.8.0.** Version 0.5.1 ran on a real iPhone (rooms, and Wi-Fi off and on again), 0.3.0 also with
saved data and codes, and the first versions on the iOS simulator and in a sandboxed Mac app. Leaderboards (0.4.0),
waiting in line (0.5.0) and what is new in 0.6.0 passed their tests on macOS against a local Ludport server, but no app has used them on a real
iPhone or Mac yet. visionOS builds, but has not been run on a visionOS device or simulator. See
[Testing](#testing).

| | |
| --- | --- |
| Platforms | iOS 15+, iPadOS 15+, macOS 12+, visionOS 1+ |
| Swift | tools 6.0, Swift 6 language mode |
| Dependencies | none |
| Privacy manifest | included (`PrivacyInfo.xcprivacy`) |

## New in 0.8.0

`room.map`: [big worlds that players build](#big-worlds-that-players-build-new-in-080), blocks, tiles or terrain, up to 4 MB, together
with players on every other platform. Nothing changes for a game that doesn't use it.

## New in 0.7.0

A new [license](#license). The code is the same as in 0.6.0.

## New in 0.6.0

Nothing changes for a game that doesn't use the new things. If your code has a `switch` over every
`RoomEvent` without a `default`, add the new cases: `.host`, `.away`, `.back`, `.moved`, and the value of `.reconnected`.

- **Racing games.** `join(sendTimes: true)` and `room.smoothed(player, .init(now: true))` draw other cars where they are now, and
  `room.startIn(ms: 4000)` starts everyone at the same moment. Recipes: [Racing games and
  shooters](https://docs.ludport.com/sdk/racing-and-shooting/).
- **`room.ping`:** the round trip to the game server in milliseconds.
- **`RoomEvent.host(id)`** when the host changes, whatever the reason.
- **Short dropouts.** With the setting `holdSeatSeconds`, a player whose connection drops keeps their place. The others
  get `.away(player)` and `.back(player)`, and `.reconnected(gap)` says how long this player was gone and how many events they missed.
- **Alone in a room.** With the setting `widenAfterSeconds`, a player who stays alone moves to a room farther away: `.moved(code, region)`.
- **The closest region is measured** before the first join, instead of going by continent.

More on [Dropouts, host and ping](https://docs.ludport.com/sdk/connection/).

## New in 0.5.1

- **A connection that dies silently is noticed.** When Wi-Fi goes out of range or the phone changes networks, nothing on
  the connection fails, and a room could look connected for minutes. LudportKit now checks the connection every 15
  seconds; without an answer the room goes to `.reconnecting` within about 30 seconds and comes back by itself.
  Your code stays the same.

## New in 0.5.0

- **Compact messages.** Everything a room sends and receives now travels in bytes instead of JSON text, a fraction of the
  size. Your code stays the same. Ludport no longer accepts the old form, so apps built with 0.4.0 or older need
  this version.
- **Raw bytes** as a value: `.bytes(data)` in state and events, read with `bytesValue`. A browser gets a `Uint8Array`.
- **`format`**, the version of your game's own messages: `Ludport.Client(publicKey: …, format: 2)`. Players with different numbers
  never share a room.
- [Waiting in line](#waiting-in-line-for-a-full-game-new-in-050) for a full game.

## Install

Swift Package Manager, from the public mirror
[github.com/Baboon-Labs/ludport-swift](https://github.com/Baboon-Labs/ludport-swift):

- **Xcode:** *File → Add Package Dependencies…*, paste `https://github.com/Baboon-Labs/ludport-swift.git`, pick
  *Up to Next Major Version* from 0.8.0, and add the **LudportKit** library to your app target.
- **Package.swift:**

  ```swift
  dependencies: [
      .package(url: "https://github.com/Baboon-Labs/ludport-swift.git", from: "0.8.0"),
  ],
  // in your target:
  .product(name: "LudportKit", package: "ludport-swift"),
  ```

Versions are plain semver tags (`0.8.0`, no `v`); a published version is never changed.

**macOS:** a sandboxed app (every Mac App Store app) needs *Signing & Capabilities → App Sandbox → Outgoing Connections
(Client)*, which is the entitlement `com.apple.security.network.client`. Without it every request fails with
`NSURLErrorCannotFindHost` (-1003), which looks like a DNS problem. LudportKit reads the app's own entitlements: when
the app is sandboxed and the entitlement is missing, it reports `NETWORK_BLOCKED` with that fix and stops retrying.
Otherwise a lookup failure is an ordinary `NETWORK_UNAVAILABLE`, and a joined room keeps trying.

No other setup: no App Transport Security exception, no Info.plist keys, no local network permission.

## Quick start

```swift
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
```

Draw other players from `room.others` (each has `id`, `name` and `state`). `Room` is an `ObservableObject`, so a
SwiftUI view that observes it redraws when anything changes; a SpriteKit scene can read `room.others` every frame.

Start joining from your model or app delegate, not only from a view's `.task`: macOS can relaunch an app hidden, and a
hidden app shows no view.

## API

Everything is on the main actor. Names follow the JavaScript SDK.

| JavaScript | Swift |
| --- | --- |
| `createClient({ publicKey, baseUrl, name, test })` | `Ludport.Client(publicKey:baseURL:name:test:region:format:player:playerStore:session:)` |
| `client.join({ room, updateHz })` | `try await client.join(room:updateHz:handlesAppLifecycle:)` → `Ludport.Room`; throws `MultiplayerError`, or `CancellationError` if the calling task is cancelled (nothing is left connected) |
| `room.players`, `room.others`, `room.me`, `room.myId`, `room.player(id)` | same; `Ludport.Player { id, name, state, away }` |
| `room.smoothed(p, { now, angles, snap })` | `smoothed(player, .init(now: true, angles: ["angle"], snap: 600))` → `JSONObject`; `now` needs `join(sendTimes: true)` |
| `room.ping` | `ping: Int?`, the round trip to the game server in ms; nil until measured |
| `room.startIn(ms)`, `room.untilStart`, `room.time` | `startIn(ms:)`, `untilStart: Double?`, `time: Double`, all in milliseconds: one start and one clock for every device |
| `room.setMine({...})`, `room.shared`, `room.setShared({...})` | `setMine(_:)`, `shared`, `setShared(_:)` with `JSONObject` (`[String: JSONValue]`) |
| `room.isHost`, `room.host`, `room.code`, `room.region` | same |
| `room.send(type, data, to?)` | `send(_:data:to:)` |
| `room.on("state" \| "join" \| "leave" \| "host" \| "away" \| "back" \| "message" \| "error" \| "reconnecting" \| "reconnected" \| "moved", fn)` | `on { event in … }` with `Ludport.RoomEvent`, or `onState`, `onJoin`, `onLeave`, `onHost`, `onMessage`, `onError`; each returns a `Subscription` (`cancel()`). Or `for await event in room.events()`. |
| `room.leave()` | `leave()` |
| `room.traffic()`, `trafficWindow(before, after)` | `traffic()`, `Ludport.TrafficWindow(before:after:)` |
| `MultiplayerError { code, message, fix, playerMessage }` | `Ludport.MultiplayerError` (same fields, plus `isCapacity`, `isRetryable` and `underlying`, the system error behind `NETWORK_UNAVAILABLE` or `NETWORK_BLOCKED`) |
| — | `room.connection` (`.connecting`, `.connected`, `.reconnecting`, `.suspended`, `.closed`), `suspend()`, `resume()` |

**What state can hold.** `JSONValue` is `null`, `bool`, `number` (Double), `string`, `array`, `object` or `bytes`
(Data, for raw bytes such as a packed map), writable with literals (`["x": 10, "ready": true]`) and readable with
`intValue`, `doubleValue`, `stringValue`, `boolValue`, `arrayValue`, `objectValue`, `bytesValue` and subscripts.
Messages travel in a compact binary form, not as JSON text. `JSONValue(encoding:)` and `.decode(_:)` bridge to your
own `Codable` types. Patches are shallow: each top-level key replaces the old value; `nil` (JSON null) removes the key.

**Drawing the others.** Call `room.smoothed(player)` every frame: it moves their numbers smoothly between two updates. In a
racing game everyone joins with `sendTimes` (15 updates a second are enough) and draws with `now`: where the others are now
instead of a moment ago. A car that hits a wall overshoots for a moment, so leave it off for players on foot.

**Sending less.** `setMine` sends only keys whose value changed since the server last got them, and nothing at all for
an unchanged patch. With `updateHz` (1–60), changes are combined and sent at most that often; `send` and `setShared`
flush pending changes first, so order is kept. Call `setMine` when your state changes, not every frame.

**Size and bad values.** Every message is checked against the room's `limits.maxFrameBytes` (16 KB) before it is
sent. A state patch too big for one message is split over several. A single value that is too big on its own, or a
number that isn't one (NaN, infinity), is not sent: the room emits an `.error` (`FRAME_TOO_LARGE` or `BAD_MESSAGE`)
and stays connected. If a message cannot be delivered, the room treats the connection as lost and reconnects.

## Saved data

Progress that survives rooms, servers and devices, kept by Ludport (docs.ludport.com saved data; the same as the
JavaScript SDK's `data` and `identity`). Switch it on in the game's settings first (until then calls answer
`SAVED_DATA_OFF`). Calls go over HTTPS straight to Ludport, never through a room: load at the
title screen and save at milestones, never per frame. Joins, player registration, saved data and identity calls all
refuse plain `http://` except to localhost.

```swift
// Loading at the title screen (nil for a new player: start with defaults).
let checkpoint = try await client.data.player.get("campaign")   // SavedValue { value, version, canUndo }

// Saving at a milestone: update() reads, applies your change and saves; if another device saved first it
// reads again and reapplies, so newer progress is never overwritten.
let v = try await client.data.player.update("campaign") { current in
    var c = (try? current?.decode(Campaign.self)) ?? Campaign()
    c.level += 1
    return try! JSONValue(encoding: c)
}
```

- `client.data.player`: `get(key)`, `list()`, `set(key, value:, version:)`, `update(key) { current in next }`,
  `undo(key, version:)`, `delete(key, version:)`, `deleteAll()`. Every change names the version it replaces; a
  mismatch throws `SAVED_DATA_VERSION_CONFLICT` (read `error.details?["currentVersion"]`, merge and save again, or
  use `update`). `update()` runs its whole read-change-save as the player the device had when it started (if the
  player changes meanwhile it stops with `PLAYER_CHANGED` before writing), and its `canUndo` is true only when
  central kept the previous version (`undoKept`; at a storage limit it may not). Writes carry an operation id and are retried after network failures, `SAVED_DATA_BUSY` and rate
  limits, so a save whose answer was lost is never applied twice; when no attempt ever answers, the call throws
  `SAVED_DATA_UNREACHABLE` — the outcome is unknown, so keep the data and save again later with `update`. Show
  "Saved" only after the call resolves.
- `client.data.game`: `get(key)`, `list()` — the creator's configuration, readable by every player.
- At a limit new saves are refused (`SAVED_DATA_LIMIT_REACHED`); undo, deletes and saves no bigger than the value
  they replace always work. Nothing a player has now is ever deleted because of a limit.
- `deleteAll()` is not retried automatically: if its answer is lost, a second delete could erase progress another
  device saved in between. On `SAVED_DATA_UNREACHABLE`, load (`get`/`list`) to see what is left and call it again.
- If the device's saved player cannot be read (locked Keychain, damaged item) calls throw
  `PLAYER_STORAGE_UNAVAILABLE` or `PLAYER_STORAGE_UNREADABLE`; a new player is never created in their place. If new
  credentials cannot be saved, `PLAYER_CREDENTIALS_NOT_SAVED` is thrown and the existing player and pending
  redemption stay as they were, so the same step can be retried.
- Never store personal details (names, emails, chat) in saved data; it isn't cheat-proof (the game's own code writes
  it), so not for prizes or rankings.

### Kept worlds

A room's shared state normally resets when everyone leaves. A game with `worlds: "keep"` (needs saved data; ADR 0044,
`docs/WORLDS.md`) keeps each named room's shared state on Ludport: players joining that room name get it in
`room.shared`, also after a server restart or on another game server. No new API: use
`join(room: "CASTLE")` and `room.setShared([...])` as always (the host only when `sharedWrite` is `"host"`).

- `join()` retries a join that answers `WORLD_UNAVAILABLE` three more times after 1, 2 and 3 seconds, then throws it
  with the server's `message` and `fix` (show `error.playerMessage`). Nothing was opened; the stored world is
  unchanged. Reconnects keep trying with the room's backoff.
- When a room loses its world (the room opened again on another server), the server sends `NODE_UNAVAILABLE` and
  closes the connection. The room reconnects by itself and reaches the room that holds the world; the error is
  delivered through the room's events as usual.
- `WORLD_LIMIT_REACHED` (a new room name past the game's world limit) is final: no retry (`error.isRetryable` is
  `false`) and `error.playerMessage` tells the player the game has reached its limit of saved rooms.
- Keep player progress in `client.data.player`, never in the world; deleting or resetting a world never touches
  player saves.

### Big worlds that players build (new in 0.8.0)

For blocks, tiles or terrain, switch the game's setting `map` on (`"anyone"`, or `"host"` when only the host may build). Then
`room.map` holds one number from 0 to 255 per cell, 64 cells high, as wide as players build, up to 4 MB packed. A player has
only the areas around them, 16 x 16 cells each:

```swift
guard let map = room.map else { return }         // nil while the setting is off
map.onArea { area in buildMesh(area) }           // the cell at area.x + a, y, area.z + b is area.cells[y * 256 + b * 16 + a]
map.onAreaGone { x, z in removeMesh(x, z) }
map.onCell { cell in changeMesh(cell) }          // x, y, z, value, from: someone else changed a cell

map.watch(x: playerX, z: playerZ, distance: 2)   // whole cells, as the player moves; distance: areas to see each way
map.set(x: x, y: y, z: z, to: stone)             // for everyone; you see it at once, so draw it yourself
```

`map.get(x:y:z:)`, `map.has(x:z:)` and `map.areas` read. 0 means "nobody changed this": make the ground from a fixed seed on
every device and store only what players change, with a number of your own for "dug away". A change that the server refuses
(`MAP_FULL`, `MAP_NOT_ALLOWED`) is taken back with `onCell`. In a kept world the map is there again next time.

### Moving a player to another device

Games with saved data can move the player between devices and platforms (recovery codes too). Codes and credentials
only travel over HTTPS; these calls refuse plain `http://` except to localhost. Redemption changes this device's
player and needs a place to keep the new credentials: a client created with your own `player:` credentials has no
player store, so `redeem()` throws `PLAYER_STORAGE_REQUIRED` before anything is sent — let LudportKit keep the
player (omit `player:`) to use codes.

```swift
// The old device shows a short code (single use, 15 minutes).
let code = try await client.identity.moveCode()   // (code, expiresAt)

// On the new device, this device becomes the same player, with the same data.
let redeemed = try await client.identity.redeem(code.code, label: "iPhone")
// redeemed.kind == "move". The player this device was before (if another one) is kept in
// client.replacedPlayers.
```

For a lost device, a recovery code shown once and kept outside the device:

```swift
let recovery = try await client.identity.recoveryCode()
// Show it and ask the player to keep it safe (a password manager, or on paper), then:
try await client.identity.confirmRecoveryCode(recovery)

// On the new device, redeeming a recovery code returns the player's next code to keep safe:
let r = try await client.identity.redeem(recovery, label: "New phone")
// Show r.recoveryCode once. Call client.identity.resume() at every start: it finishes a recovery
// that stopped halfway (closed app, lost answer) and returns the code to show again.
```

`client.identity.devices()` lists the devices that can still sign in and whether a confirmed recovery code exists;
`revokeDevice(id)` removes one (refused for the last device when there is no recovery code; removing this device
forgets the player here). A code entry screen, SwiftUI:

```swift
struct CodeScreen: View {
    let client: Ludport.Client
    @State private var code = ""
    @State private var message = ""

    var body: some View {
        VStack(spacing: 16) {
            Text("Move your progress to this device")
            TextField("ABCD-EFGH", text: $code)
                .textInputAutocapitalization(.characters)
                .multilineTextAlignment(.center)
            Button("Move my progress") {
                Task {
                    do {
                        let r = try await client.identity.redeem(code, label: "This device")
                        if let next = r.recoveryCode {
                            message = "Done. Keep this new recovery code safe: \(next)"
                        } else {
                            message = "Done: this device is your player."
                        }
                    } catch {
                        message = (error as? Ludport.MultiplayerError)?.playerMessage
                            ?? error.localizedDescription // wrong, used or expired codes say what to do
                    }
                }
            }
            Text(message)
        }
    }
}
```

Never show codes to other players, and never log them. A redemption that stopped halfway resumes when the code is
typed again on the same device — the request id is kept on the device, never the code. Saved data and identity calls
never touch the main thread's networking budget: they run on `URLSession` in the background and resolve on the main
actor.

## Leaderboards (new in 0.4.0)

Rankings for the whole game, across every room, server and region (docs.ludport.com leaderboards; the same as the
JavaScript SDK's `client.leaderboards`). They need no room, so they work in single-player games too. Create the
leaderboards first, in the dashboard or through the Ludport MCP server.

```swift
let result = try await client.leaderboards.submit("high-scores", score: 1200, name: "Ada")
print(result.improved, result.you.rank, result.you.score)      // only a better score replaces the old one

let page = try await client.leaderboards.top("high-scores", limit: 10)
for row in page.top { print(row.rank, row.name, row.score, row.isYou) }
print(page.you?.rank ?? 0)                                     // nil until this player has a score
```

- `list()`, `submit(board, score:, name:)`, `top(board, limit:, offset:)`, `me(board)`, `removeMine()`.
- Names are public. Without `name` the client's own name is used; Ludport cleans it and never shows a player id.
- The score belongs to the same player as rooms and saved data, so it follows a move or recovery code.
- Submit at the end of a run, never per frame. A submit whose answer was lost is retried with the same operation id;
  `LEADERBOARD_UNREACHABLE` means the outcome is unknown, and sending the score again is always safe.
- **Not cheat-proof.** The app sends the score, so a determined player can send a false one. Set a lowest and highest
  possible score on the leaderboard, remove bad entries in the dashboard, and don't attach prizes to a ranking.

## Waiting in line for a full game (new in 0.5.0)

With the setting **Let players wait in line when the game is full** (`waitingLine`), `join` can wait instead of throwing:

```swift
let room = try await client.join(waitInLine: .init(
    onPlace: { place in status = "The game is full. You are number \(place) in line." },
    onTurn: { seconds in await askStillThere(for: seconds) } // optional
))
```

A seat is held for 15 seconds when it is the player's turn. Without `onTurn` they join at once; with it, return `true` to
take the seat. `false`, or no answer in time, throws `TURN_MISSED`. Cancel the task to leave the line. An app in the
background can't keep its place for longer than 30 seconds.

## What it does for you

- **Identity.** The first join creates a player; its credentials are saved in the Keychain (one item per game: service
  `com.ludport.player`, account = public key, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so they are not
  synced or restored to another device). Later joins send them, so the player keeps its id across launches. If the
  server no longer accepts them (`PLAYER_AUTH_FAILED`), the player joins once as new and the old credentials are
  kept in `replacedPlayers` (and the store under "<publicKey>.replaced"); `onPlayerReplaced` tells the game. Set
  `replacePlayer = false` to get the error instead; a game that keeps saved data is never replaced. Pass
  `playerStore: Ludport.MemoryPlayerStore()` or your own `PlayerStore` to keep them elsewhere, or `player:` to manage
  them yourself.
- **Reconnects.** Any lost connection asks `/v1/join` for a new single-use ticket with the same room and player, with
  bounded exponential backoff and jitter (0.5 s doubling up to 15 s). The backoff starts again from 0.5 s only after a
  connection has stayed up for 10 seconds, so a room that keeps dropping right after joining is retried more and more
  slowly instead of in a tight loop. `SERVER_MAINTENANCE` rejoins at once. There is only ever one connection attempt:
  a new one, `suspend()`, `leave()` or cancelling the joining task ends the one before, and late answers to an ended
  attempt are ignored. Errors that joining again cannot fix (`GAME_NOT_FOUND`, `GAME_ARCHIVED`, `ACCOUNT_SUSPENDED`,
  `UNSUPPORTED_VERSION`, `NETWORK_BLOCKED`…) close the room with an `.error` and a `.closed` event. Show a short
  "Reconnecting…" while `room.connection == .reconnecting`.
- **State after a reconnect.** If the room comes back without your state (its server restarted, or it was closed while
  your app was in the background), your own state, and the shared state if you are now host, are sent again: split to
  the frame limit and paced to the room's message and byte rates, with anything you send meanwhile queued after it.
  What is sent again is the state from the moment the connection was lost. If the room kept your state, the server's
  copy is used. Either way, changes you make while `connection` is `.reconnecting` or `.suspended` update `room.me`
  only and are not sent, the same as the JavaScript SDK: call `setMine` again after `.reconnected` for anything that
  must reach the others.
- **What a returning player missed.** `.reconnected(let gap)` tells: `gap.seatKept` (the others saw them away, not leaving; only
  in games with the setting `holdSeatSeconds`), `gap.awayMs` and `gap.missedEvents`. Events are never sent again, so keep
  what matters in the state. The others get `.away` and `.back`. A new host is always a `.host(id)` event.
- **A player who is alone.** In games with the setting `widenAfterSeconds` the room moves a player who stays alone to a room in
  another region, on the same `Room` object, and emits `.moved(code:region:)`. Their own state goes along.
- **App lifecycle.** On iOS, iPadOS and visionOS the system suspends background apps and their sockets. The room closes
  its connection when the app goes to the background (`.suspended`) and joins the same room again when it comes back,
  with the same player. macOS apps keep running when hidden, so nothing changes there. Turn it off with
  `join(handlesAppLifecycle: false)` and call `suspend()` / `resume()` yourself.
- **Errors for players.** `error.playerMessage` is a sentence without codes, the same text as the JavaScript SDK.

Server hosts, ports and regions always come from the join answer; only `https://api.ludport.com` is built in. Never
put the game's secret key or an account key in an app.

## Privacy

`PrivacyInfo.xcprivacy` declares: no tracking; *User ID* (the random player id and the player name the game sets) and
*Gameplay Content* (the state and events the game sends), linked to the user, for app functionality. LudportKit uses no
required-reason APIs (no `UserDefaults`, file timestamps, boot time or disk space). In App Store Connect, declare the
same, plus anything your game itself sends. If your game shows player names or chat, App Review expects a way to filter,
report and block; Ludport only relays.

## Testing

```sh
swift test                                   # unit tests: messages, patches, backoff, errors, protocol handling
LUDPORT_TEST_KEYCHAIN=1 swift test           # also the Keychain store (writes and deletes one login-keychain item)

# integration: real rooms against a stack (every player joins with test: true)
LUDPORT_TEST_BASE_URL=http://localhost:8787 LUDPORT_TEST_PUBLIC_KEY=pk_... swift test --filter IntegrationTests
```

The unit tests include connection handling against an in-process mock server: suspension and cancellation at each
step of a join, late answers from ended attempts, rapid background and foreground, failed sends, numbers that aren't
one, state restore near the frame limit and under the byte rate, backoff growth and reset, `SERVER_MAINTENANCE`,
permanent errors and `leave()` during a reconnect.

The integration tests play two clients in one room both ways (state, events, direct events, shared state), keep the
player id across clients with the same store, reconnect after a dropped socket and restore state, suspend and resume
into the same room, and check `GAME_NOT_FOUND`. Use a game made for testing.

For automated runs and development builds, pass `test: true` so these players stay out of the game's metrics. A shipped
app must not set it.

[Examples/LudportCheck](Examples/LudportCheck) is a device check app (iOS and sandboxed macOS); `xcodegen generate`
there, and pass your game's public key with `--public-key`.

Results on 20 December 2026, with a test game and a JavaScript SDK player in the same room. First run, against the
hosted service:

| Check | iOS simulator (iPhone 17, iOS 26.5) | iPhone 13 Pro (iOS 27.2.1, Wi-Fi) | macOS 27.2.1, App Sandbox |
| --- | --- | --- | --- |
| First join, new player (launch to joined) | PASS 1.23 s | PASS 1.07 s | PASS 1.13 s |
| State and events both ways, reply to a wave | PASS | PASS | PASS |
| Relaunch keeps the player id (Keychain) | PASS | PASS | PASS |
| Dropped socket → reconnected | PASS 1.43 s | PASS 1.37 s | PASS 1.38 s |
| Background → suspended, foreground → same room, same player | PASS | PASS | n/a (stays connected when hidden: PASS) |
| Sandbox without `network.client` | n/a | n/a | `NETWORK_BLOCKED` with the fix, as intended |

After the connection-handling fixes, against a local server: 51 unit tests (5 runs, and once with the thread
sanitizer) and 6 integration tests pass; on the iOS simulator background and foreground rejoin the same room; on
macOS a sandboxed app without `network.client` reports `NETWORK_BLOCKED`, and with it an unknown host reports
`NETWORK_UNAVAILABLE` (retryable). The package builds for iOS, the iOS and visionOS simulators and macOS.

## Differences from the JavaScript SDK

- **Region.** Like the JS SDK, the first join without a room code times each of the game's regions and starts in the closest;
  `client.measuresLatency = false` skips it. The JS SDK can also take a region per join (`join({ region })`); here set
  `client.region` before joining.
- **Notices.** The JS SDK can show a small notice in the page when a game is full; LudportKit never draws UI. Show
  `error.playerMessage` yourself.
- **Identity storage.** The Keychain, one saved player per game per device (the JS SDK uses `localStorage`, and gives
  each browser tab its own player). An unfinished code redemption is kept in UserDefaults (its request id only,
  never the code), like the JS SDK's `localStorage`.
- **Saved data.** `client.data` and `client.identity` match the JS SDK call for call (`get`/`list`/`set`/`update`/
  `undo`/`delete`/`deleteAll`, `moveCode`/`recoveryCode`/`confirmRecoveryCode`/`redeem`/`resume`/`devices`/
  `revokeDevice`), with `async`/`await` instead of promises; errors carry `details` (e.g. `currentVersion` on a
  conflict).
- **Unchanged state.** The JS SDK without `updateHz` sends every `setMine` patch, even one that changes nothing, and
  counts it in `traffic().unchangedMine`; LudportKit drops it, so that count stays 0 unless the server refused a
  message.
- **Frame size.** LudportKit splits a state patch that is too big for one message and refuses a single value that is
  too big, instead of sending it and having the server close the connection. It reports NaN and infinity;
  JavaScript would send them as `null`, which deletes the key.
- **Backoff.** LudportKit waits 0.5 s doubling to 15 s with jitter and starts again only after a connection has stayed
  up for 10 s; the JS SDK waits 0.5 s doubling to 10 s, without jitter, and starts again at every welcome.
- **Player order.** Both keep the order the server lists players in (the room's join order), with later joins appended.
- **Extras.** `room.connection`, `suspend()` / `resume()` and app lifecycle handling, `events()` as an `AsyncStream`.
- **Not yet.** Verified TLS TCP transport (`engine: "native-tls"`); WebSocket over 443 is the recommended transport
  for apps.

## Source and releases

LudportKit is developed in Ludport's main repository and published here, one commit per release, tagged with its
version. Issues are welcome on GitHub; pull requests can't be merged here, so describe the change in an issue instead.

## License

Your game can use this library free of charge, whether you sell the game or give it away, as long as the library connects
it to Ludport. You may change the library for your game. Using it with another service, building a competing service from it
or publishing it as your own library is not allowed.

Games released under the GPL can use it too: take it under the GPL (version 2 or later) instead.

[LICENSE](LICENSE) has the full text of the Ludport Library License 1.0, and [LICENSE-GPL](LICENSE-GPL) that of the GPL.
Samples and code examples are yours to copy, without conditions.
