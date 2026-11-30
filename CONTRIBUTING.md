# Contributing

## Flow

1. Branch from `main`: `feat/…`, `fix/…`, `docs/…`.
2. Keep commits small, one change each, with a clear message
   (`server: rate-limit code lookups`, `ios: haptics on finder screen`).
3. Run the checks before you push:
   ```bash
   make test          # server unit tests
   make ios-build     # needs Xcode
   ```
4. Open a pull request into `main`. CI must pass before merge.

## Protocol changes

Anything that changes bytes on the wire (records, Bluetooth frames, server
messages) must update [docs/protocol.md](docs/protocol.md) in the same pull
request, and must stay compatible with clients already in use or bump the
version byte.

## Layout

```
ios/project.yml        XcodeGen spec; regenerate with `make ios-project`
ios/RainbowTag/Engine       mesh engine: Bluetooth, location, server sync, UWB
ios/RainbowTag/Storage      SQLite
ios/RainbowTag/UI           SwiftUI screens
server/cmd             server entry point
server/internal/api    HTTP and WebSocket handlers
server/internal/store  Postgres and in-memory stores
```
