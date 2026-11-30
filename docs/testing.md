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
