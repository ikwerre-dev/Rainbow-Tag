# Rainbow Tag

Find your friends at a party, a festival or anywhere crowded, with or without
signal.

Rainbow Tag keeps a small group of phones (up to about 20 people) aware of where
everyone is. It uses three paths at once and picks whatever works:

| Path | Used when | What it gives |
|---|---|---|
| **Bluetooth** | a friend is within ~10–30 m | their position, plus "warmer / colder" |
| **Mesh** | a friend is out of your range, but someone in between isn't | their position, passed phone to phone |
| **Internet** | any phone in the group has signal | everyone's position, through a small server |

Up close, two iPhones (iPhone 11 or later) also use **UWB** for an exact
distance and an arrow that points at your friend.

Every phone is a router: it keeps the newest known position of every member,
passes it to nearby friends over Bluetooth, and uploads it when it has
internet. A phone with signal also downloads positions from the server and
passes them into the local mesh.

Positions are end-to-end encrypted with a key that only group members have.

## Repository

```
ios/      iPhone app (Swift, SwiftUI, CoreBluetooth, NearbyInteraction)
server/   relay server (Go, Postgres)
docs/     protocol and testing guides
```

## Quick start

Server (needs Docker and Go 1.23+):

```bash
make db-up      # start Postgres in Docker
make server     # run the server on :8080
make test       # run server tests
```

iPhone app (needs Xcode 16+ and XcodeGen):

```bash
make ios-project   # generates ios/RainbowTag.xcodeproj
open ios/RainbowTag.xcodeproj
```

See [docs/testing.md](docs/testing.md) for testing on real phones, and
[docs/protocol.md](docs/protocol.md) for how the mesh and encryption work.

## Status

Early. iPhone only for now; an Android app is planned and will speak the same
protocol.

## License

[MIT](LICENSE)
