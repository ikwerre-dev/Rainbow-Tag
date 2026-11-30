# Protocol

This is the wire format every Rainbow Tag client speaks. An Android client must
follow it exactly to join the same groups.

## Group

A group is created on a phone and has:

| Field | Size | Notes |
|---|---|---|
| `id` | UUID | random; the server keys everything by it |
| `key` | 32 bytes | random; never leaves group members, except to the server for join-by-code (see below) |
| `code` | 5 digits | short join code, e.g. `04821`; the server may replace it if taken |

Derived values:

- `groupTag` = first 4 bytes of `SHA-256("rainbowtag-tag" ‖ key)`. Lets a phone
  drop Bluetooth frames from other groups without trying to decrypt them.
- `wsToken` = lowercase hex of `HMAC-SHA256(key, "rainbowtag-ws-v1:" ‖ id)`.
  Proves to the server that a WebSocket client is a member.

### Joining

- **QR code** (works offline): `rainbowtag://join?g=<id>&c=<code>&k=<base64url key>`
- **5-digit code** (needs internet): `GET /v1/groups/{code}` returns the id
  and key. The server knows the key so it can answer this. Codes expire with
  the group (48 h after creation, extended while the group is used) and
  lookups are rate-limited per IP.

## Record

A record is one member's latest state. Plaintext layout, little-endian:

| Field | Type | Notes |
|---|---|---|
| version | u8 | `1` |
| memberID | 8 bytes | random per member per group |
| seq | u32 | increases with every new record from that member |
| timestamp | u32 | unix seconds when created |
| lat | i32 | degrees × 1e7; `INT32_MIN` = no fix |
| lon | i32 | degrees × 1e7 |
| accuracy | u16 | metres, capped at 65535 |
| battery | u8 | 0–100, 255 = unknown |
| avatar | u8 | index into the avatar list |
| nameLength | u8 | ≤ 20 |
| name | bytes | UTF-8 nickname |

## Envelope

What travels and what the server stores:

```
memberID (8) ‖ seq (u32 LE) ‖ sealed
sealed = ChaCha20-Poly1305(key, nonce = random 12 bytes,
                           aad = memberID ‖ seq LE, plaintext = record)
       = nonce (12) ‖ ciphertext ‖ tag (16)
```

`memberID` and `seq` are in the clear so relays and the server can keep the
newest record per member without the key. They are bound by the AAD, so a
relay cannot change them.

**Merge rule:** for each memberID keep the envelope with the highest `seq`
that decrypts. Ignore anything older than 30 minutes.

## Bluetooth

| | UUID |
|---|---|
| Service | `6E3F1A40-7C2B-4D8E-9F51-2B7A9C0D4E10` |
| Records characteristic (write, notify) | `6E3F1A41-7C2B-4D8E-9F51-2B7A9C0D4E10` |
| UWB characteristic (write, read) | `6E3F1A42-7C2B-4D8E-9F51-2B7A9C0D4E10` |

Every phone advertises the service and scans for it. iOS cannot put custom
data in an advertisement, so data moves over a short connection:

1. The scanning phone connects, subscribes to Records, and writes its frames.
2. The other phone notifies its frames as soon as the subscription starts.
3. The scanning phone disconnects after a few seconds. It waits at least
   15 s before syncing with the same phone again.

Frame on the Records characteristic:

```
0xF1 ‖ flags (u8) ‖ hops (u8) ‖ groupTag (4) ‖ envelope
flags bit 0 = this is the sender's own record
```

The first frame each side sends is its own record with bit 0 set, so the
other side can tell which member a Bluetooth device belongs to (Bluetooth
addresses rotate). A relayed record is sent with `hops` + 1. Frames with
`hops` > 8 are dropped.

UWB characteristic: `memberID (8) ‖ NIDiscoveryToken (NSKeyedArchiver)`.
The scanning phone writes its token (a long write, since tokens are bigger
than one packet), then reads the characteristic to get the other phone's
token. Both start a NearbyInteraction session with the other's token. A phone
only answers members already in its table. Only used while both apps are
open, and only for the friend on the finder screen.

## Server

| Endpoint | |
|---|---|
| `POST /v1/groups` | body `{"id","key","code"}` (key base64). Returns `{"code","expiresAt"}`. Idempotent for the same id and key. |
| `GET /v1/groups/{code}` | returns `{"id","key","code","expiresAt"}` |
| `GET /v1/ws?group=<id>&token=<wsToken>` | WebSocket |
| `GET /healthz` | |

WebSocket messages are JSON text frames. `m` is the memberID in hex, `s` the
seq, `d` the base64 `sealed` bytes.

```jsonc
// client → server
{"type": "put", "records": [{"m": "a1b2c3d4e5f60718", "s": 42, "d": "…"}]}
// server → client: the full table on connect, then every accepted change
{"type": "records", "records": [{"m": "…", "s": 42, "d": "…"}]}
```

A phone uploads its own records and every record it received over Bluetooth.
That is how a phone with signal bridges the local mesh to the rest of the
group.
