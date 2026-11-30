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
| altitude | i32 | centimetres above sea level; `INT32_MIN` = unknown |
| altitudeAccuracy | u16 | centimetres; 65535 = unknown |
| floor | i8 | building floor from the OS; -128 = unknown |
| motion | u8 | 0 unknown, 1 still, 2 walking, 3 running, 4 cycling, 5 in a vehicle |
| chatKey | 32 bytes | X25519 public key for direct messages; all zero = none |

The last five fields were added after the first release. Decoders must
ignore bytes after the fields they know, and treat a record that ends after
`name` as having all five unknown.

Altitude comes from the barometer where the phone has one (fused with GPS
by the OS), otherwise from GPS. Barometric altitude is precise to about a
metre between phones in the same place, so "one floor up" is reliable
indoors; GPS altitude alone is only good to 10–20 m.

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

## Chat

Messages go to the whole group or to one member. They travel through the
server and, phone to phone, over Bluetooth (see "Chat over Bluetooth"
below), so the group can talk with no signal.

Keys, with HKDF-SHA256 (32-byte output):

- group messages: `chatKey = HKDF(ikm = group key, salt = "", info = "rainbowtag-chat-v1")`
- direct messages: `dmKey = HKDF(ikm = X25519(my private key, their chatKey),
  salt = group id (the lowercase UUID string as UTF-8),
  info = "rainbowtag-dm-v1" ‖ lower memberID ‖ higher memberID)`, member IDs
  compared byte by byte. Each member makes a new X25519 key pair per group
  and publishes the public half in its record. Other members cannot read a
  direct message even though they hold the group key.

Plaintext, little-endian:

| Field | Type | Notes |
|---|---|---|
| version | u8 | `1` |
| messageID | 8 bytes | random |
| from | 8 bytes | sender's memberID |
| to | 8 bytes | recipient's memberID; all zero = the whole group |
| timestamp | u32 | unix seconds |
| kind | u8 | `1` = text |
| textLength | u16 | ≤ 600 |
| text | bytes | UTF-8 |

Sealed like records: `nonce (12) ‖ ChaCha20-Poly1305(key, nonce, aad = messageID, plaintext) ‖ tag (16)`.
The messageID travels in the clear next to it so the server can drop
duplicates. A receiver tries the group key, then the direct-message key of
each member who published a chatKey, and drops the message if none opens it
or the messageID inside differs from the one outside.

## Public mode

Off by default. When a member turns it on, Rainbow Tag users outside their
group who also have public mode on can see them nearby and send them direct
messages. Turning it off stops all of it straight away.

### Identity

A phone in public mode has a public X25519 key pair, separate from any
group, kept until the user resets it. `publicID` = first 8 bytes of
`SHA-256(public key)`.

### Card

What others see. Plaintext (it is meant to be public), little-endian:

| Field | Type | Notes |
|---|---|---|
| version | u8 | `1` |
| publicKey | 32 bytes | X25519 |
| timestamp | u32 | unix seconds |
| lat | i32 | degrees × 1e7, **rounded to 0.001° (about 100 m)**; `INT32_MIN` = hidden |
| lon | i32 | same rounding |
| avatar | u8 | |
| nameLength | u8 | ≤ 20 |
| name | bytes | UTF-8 |
| bioLength | u8 | ≤ 60 |
| bio | bytes | UTF-8, e.g. "Here for the DJ" |

A card older than 3 minutes is dropped.

### Public direct messages

The same plaintext layout as chat messages, with `from` and `to` set to
publicIDs (never all zero). Key:

`publicKey = HKDF(ikm = X25519(my private key, their public key), salt = "rainbowtag-public",
info = "rainbowtag-public-dm-v1" ‖ lower publicID ‖ higher publicID)`

Sealed as chat messages are (`nonce ‖ ciphertext ‖ tag`, aad = messageID),
then prefixed with the sender's public key, so a receiver can open it even
if the sender has walked out of range:

`publicDM = sender publicKey (32) ‖ nonce (12) ‖ ciphertext ‖ tag (16)`

A receiver checks that `to` is its own publicID and `from` is the publicID of
the prefixed key (`SHA-256(key)[:8]`).

### Over Bluetooth

- Card frame: `0xF3 ‖ card`. Sent on every sync by phones in public mode,
  never relayed, so "nearby" means within Bluetooth range; the signal
  strength gives a rough distance.
- Public DMs ride chat frames (`0xF2`) with `groupTag` = `00 00 00 00`,
  carrying the `publicDM` bytes, relayed between phones in public mode like
  group chat. They are not bridged to the server by relays (the recipient
  isn't visible to them); the sender sends over both paths itself.

### Over the internet

WebSocket `GET /v1/public` (no token). JSON text frames:

```jsonc
// client → server, on connect and every 30 s while public mode is on:
// your card and the geohash cells you want to see (precision 5, ~5 km;
// your own cell and its 8 neighbours)
{"type": "hello", "card": "<base64>", "cell": "s14b2", "watch": ["s14b2", "…"]}
// server → client: cards in the watched cells, seen in the last 3 minutes;
// all of them after a hello, then each new or updated card in those cells
{"type": "cards", "cards": [{"c": "<base64 card>", "t": 1764520000000}]}

// client → server: a public DM, to a publicID in hex
{"type": "dm", "to": "0011223344556677", "i": "<messageID hex>", "d": "<base64 publicDM>"}
// server → client: DMs addressed to the publicID of the card in your last
// hello, kept 48 h and sent on hello, then as they arrive; also echoes your
// own sent DM back as a delivery receipt
{"type": "dms", "messages": [{"i": "…", "d": "…", "t": 1764520000000}]}

// client → server: stop being visible (also happens on disconnect)
{"type": "bye"}
```

The server sees the card (meant to be public) and who messages whom by
publicID, but not message contents. Rate limits: 1 hello per 5 s, 5 DMs per
second (bursts of 10), cards ≤ 200 bytes, `publicDM` ≤ 1100 bytes.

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

### Chat over Bluetooth

Chat rides the same Records characteristic as records, in its own frame:

```
0xF2 ‖ hops (u8) ‖ groupTag (4) ‖ messageID (8) ‖ part (u8) ‖ parts (u8) ‖ data
```

`data` is one slice of the sealed message (the same bytes the server
carries). A notification between iPhones holds about 180 bytes and a
message can be about 650, so a message is split into at most 16 parts of
whatever fits the link, and put back together by messageID. Parts may
arrive in any order and over several syncs; an unfinished message is
dropped after 2 minutes. We split instead of capping the length because
capping would make long messages silently fail only when offline.

Every phone keeps the sealed messages of the last 6 hours (up to 150),
including direct messages between other members, which it carries without
being able to read them. On each sync it hands a nearby phone up to the 20
newest messages that phone doesn't already have, with `hops` + 1, and it
remembers which phone has which so the next sync is cheap. Frames with
`hops` > 8 are dropped.

Bridging works both ways: a phone with internet uploads every message it
hears over Bluetooth (the server ignores ones it already has), and carries
messages from the server out to nearby phones. A sender sees "Sent nearby"
once its message has been handed to another phone, and a tick once the
server has it.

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

Chat on the same WebSocket. `i` is the messageID in hex, `d` the base64
sealed bytes, `t` the time the server accepted it (unix milliseconds).

```jsonc
// client → server: at most 16 messages, each sealed ≤ 1024 bytes
{"type": "say", "messages": [{"i": "0011223344556677", "d": "…"}]}
// server → client: on connect, the group's last 200 messages from the past
// 48 h, oldest first; then every newly accepted message, to every member
// including the sender (that is the sender's delivery receipt)
{"type": "chat", "messages": [{"i": "…", "d": "…", "t": 1764520000000}]}
```

The server keeps a message for 48 hours, ignores a messageID it already has,
and accepts at most 5 messages a second per connection (bursts of 10).
