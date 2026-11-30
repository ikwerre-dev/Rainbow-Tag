# Testing

## 1. Server

Needs Docker and Go.

```bash
make db-up     # Postgres on 127.0.0.1:5434
make test-db   # all server tests, including against Postgres
make server    # serves on :8080
```

Smoke test from another terminal:

```bash
curl localhost:8080/healthz
curl -X POST localhost:8080/v1/groups -H 'content-type: application/json' \
  -d '{"id":"6e3f1a40-7c2b-4d8e-9f51-2b7a9c0d4e10","key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","code":"12345"}'
curl localhost:8080/v1/groups/12345
```

## 2. App in the Simulator

Needs Xcode 16 or later (Mac App Store) and XcodeGen (`brew install xcodegen`).

```bash
make ios-project
open ios/RainbowTag.xcodeproj
```

Pick an iPhone simulator and press Run (⌘R). Unit tests: ⌘U.

The Simulator has **no Bluetooth and no UWB**, so it only tests the screens
and the internet path:

- Create a group, check the code and QR, set a nickname and avatar.
- Run a second simulator (another device model), join with the code.
  Both should appear to each other with the **Internet** chip.
- Fake positions with Features → Location → Custom Location in each
  simulator. Distance and the map line should update.

## 3. App on real iPhones

1. Copy `ios/Config/Local.xcconfig.example` to `ios/Config/Local.xcconfig`
   and fill in your team ID, a bundle ID of your own, and your Mac's Wi-Fi
   address for `RAINBOWTAG_SERVER_URL` (phones and Mac on the same Wi-Fi).
2. `make ios-project`, plug in an iPhone, pick it in Xcode, Run.
   First time: enable Developer Mode on the phone (Settings → Privacy &
   Security) and trust your developer certificate.
   A free Apple account works, but the app expires after 7 days.
3. Repeat for each phone. Allow Bluetooth, Location (then **Always** when
   asked), and Camera.

For tests away from your Wi-Fi, deploy the server somewhere with HTTPS
(`docker compose --profile full up` on a VPS behind a TLS proxy, with
`TRUST_PROXY=1`) and point `RAINBOWTAG_SERVER_URL` at it.

## Fake friends from the terminal

With one phone (or one Simulator) you can still test finding someone:
`rainbowtag-fake` joins your group by its code, through the server, and
plays a friend you steer by typing. It reads your phone's position from the
group and stands where you say, so the finder, the map line and the Live
Activity all react.

```bash
make server                       # in one terminal
make fake CODE=04821 NAME=Ada     # in another; the code is on the app's home screen
```

Then type, for example:

```
dist 200      200 m from you
dir sw        to the southwest (n, ne, e, … or degrees)
walk 3        walk towards you at 3 m/s ("away" walks off, "stop" stops)
here          right next to you
battery 12    low battery
silent        stop sending; the Live Activity shows "Signal lost" after 2 min
name Bob      rename; "avatar 7" changes the emoji
up 6          6 m above you ("down 3" is below); "floor 2" sets the floor
motion cycling  show as cycling (still, walking, running, vehicle; "auto"
              goes back to following the walking speed)
say hi all    message the whole group
dm on my way  direct message to the phone it follows
dm @Bob hi    direct message to another member by name
who           everyone in the group, with height, floor and motion
help          all commands
```

Chat shows up in the terminal as `💬 Robin: hello` for the group and
`🔒 Robin → you: hi` for direct messages, including the last 48 h of
history when the fake joins. Its own messages print once the server has
them (that's the delivery receipt). A fake prints only what it can open, so
a direct message between two others never shows. Height is 20 m plus the
`up` offset until your phone sends an altitude, then your altitude plus
the offset.

Run it again in more terminals with other names for more friends. Flags
set the starting state: `go run ./cmd/rainbowtag-fake -code 04821 -name Ada
-avatar 3 -dist 80 -dir n -battery 40` (from `server/`).

Limits: it only talks to the server, so the app sees it "via internet" with
GPS distances. Bluetooth, mesh and UWB can't be faked from a terminal. The
Simulator has no GPS fix of its own until you set one under **Features →
Location**; until then, use `at <lat>,<lon>` to place the fake near a spot.

### Strangers in public mode

With `-public` the fake plays a stranger instead of a friend: no group and
no code. It shows a card in public mode (over `/v1/public`) and sends and
receives public DMs, so you can test what the app shows nearby.

```bash
cd server
go run ./cmd/rainbowtag-fake -public -name Zoe -bio "Here for the DJ" -near 51.5007,-0.1246
```

A stranger can only see the people in its own geohash cell and the 8
around it, so it first has to know where to look:

- `at <lat>,<lon>` (or `-at`) puts it at that spot, 150 m off by default.
- `near <lat>,<lon>` (or `-near`) makes it look around that spot, with its
  position hidden, and then stand near the newest card it sees: a real phone
  first, otherwise another fake. `follow <name>` picks someone by name.

Use your phone's rough position for either; the app's card is only precise
to about 100 m anyway. Then type, for example:

```
bio Lost my friends   change the bio on the card
dm hi there           direct message to the person it is near
dm @Robin hi          direct message to someone by name
who                   everyone it has seen, with distance and how long ago
hide                  stop being visible (the app drops the card after 3 min)
show                  be visible again; DMs sent meanwhile arrive now
dist 40 / dir sw / walk / away / stop / here   as in group mode
```

Public DMs print as `🔒 Robin → you: hi`, and its own once the server has
them. It says hello every 30 s and soon after any change to its card. Its
key comes from its name, so a stranger restarted under the same name gets
the DMs sent to it in the last 48 h, and other fakes know it is a fake.

Two strangers 10 km apart (`at 51.5007,-0.1246` and `at 51.59,-0.1246`)
never see each other: test that the app doesn't show people outside the
cells around it.

## 4. Field tests

Use at least 2 iPhones; 3 to test the mesh. For each, note what the
finder screen shows (distance, chips, "seen … ago").

| # | Setup | Expect |
|---|---|---|
| A | Both online, Bluetooth off on one | Each other via **Internet**, GPS distance |
| B | Both in Airplane mode with Bluetooth turned back on, same room | **Bluetooth** chip, "~ m" distance, updates every ~15 s |
| C | 3 phones in Airplane + Bluetooth: A and C far apart (different floors or 50 m+), B in between | C sees A with **Mesh · 1 hop** |
| D | A in Airplane + Bluetooth; B online next to A; C online far away | C sees A via **Internet** (B bridged it) |
| E | Like B, then lock both screens and pocket them for 10 min | "Seen" stays under ~1 min. This is the key background test |
| F | Two iPhone 11 or later, apps open, finder open on each other, within ~9 m line of sight | **UWB** chip; the arrow points at the other phone |
| G | Finder open, walk toward your friend | Taps speed up and get stronger |
| H | Join by 5-digit code (online) and by QR (Airplane mode) | Both join the same group |

Things worth writing down for each run: phone models, iOS versions, Low
Power Mode on or off, how long until a friend first appears, the longest
"seen … ago" with screens locked, battery used per hour.

## Known limits

- iPhone only for now. Android must follow [protocol.md](protocol.md).
- Two iPhones with the app in the background find each other more slowly
  than with the app open. Test E measures how much.
- UWB needs both apps open, and gives a direction only when the phones can
  "see" each other (not through bodies or pockets).
- GPS indoors is poor. Bluetooth then gives a rough distance only.
