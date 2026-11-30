package main

// Public mode: the fake plays a stranger nearby (docs/protocol.md, "Public
// mode"), over the server's /v1/public WebSocket.
//
//	go run ./cmd/rainbowtag-fake -public -name Zoe -bio "Here for the DJ"

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"golang.org/x/crypto/chacha20poly1305"
)

const (
	maxCardName     = 20
	maxCardBio      = 60
	cardTTL         = 3 * time.Minute
	helloEvery      = 30 * time.Second
	helloMinGap     = 5 * time.Second // the server drops hellos closer than this
	geohashCells    = 5
	geohashAlphabet = "0123456789bcdefghjkmnpqrstuvwxyz"
)

// card is a public-mode card, as in docs/protocol.md.
type card struct {
	pub       []byte // X25519, 32 bytes
	timestamp uint32
	lat, lon  float64 // already rounded to 0.001° when decoded
	hasPos    bool
	avatar    int
	name, bio string
}

// roundCoord is a coordinate in the card's units (degrees × 1e7), rounded to
// 0.001°.
func roundCoord(deg float64) int32 { return int32(math.Round(deg*1000) * 10000) }

func (c card) encode() []byte {
	b := []byte{1}
	b = append(b, c.pub...)
	b = binary.LittleEndian.AppendUint32(b, c.timestamp)
	if c.hasPos {
		b = binary.LittleEndian.AppendUint32(b, uint32(roundCoord(c.lat)))
		b = binary.LittleEndian.AppendUint32(b, uint32(roundCoord(c.lon)))
	} else {
		b = binary.LittleEndian.AppendUint32(b, uint32(0x80000000)) // INT32_MIN = hidden
		b = binary.LittleEndian.AppendUint32(b, 0)
	}
	b = append(b, byte(c.avatar))
	name := truncate(c.name, maxCardName)
	b = append(b, byte(len(name)))
	b = append(b, name...)
	bio := truncate(c.bio, maxCardBio)
	b = append(b, byte(len(bio)))
	return append(b, bio...)
}

func decodeCard(b []byte) (card, bool) {
	const fixed = 1 + 32 + 4 + 4 + 4 + 1 // up to and including avatar
	if len(b) < fixed+2 || b[0] != 1 {
		return card{}, false
	}
	c := card{pub: b[1:33], timestamp: binary.LittleEndian.Uint32(b[33:]), avatar: int(b[45])}
	lat, lon := int32(binary.LittleEndian.Uint32(b[37:])), int32(binary.LittleEndian.Uint32(b[41:]))
	c.hasPos = lat != math.MinInt32
	c.lat, c.lon = float64(lat)/1e7, float64(lon)/1e7
	rest := b[fixed:]
	n := int(rest[0])
	if n > maxCardName || len(rest) < 1+n+1 {
		return card{}, false
	}
	c.name, rest = string(rest[1:1+n]), rest[1+n:]
	n = int(rest[0])
	if n > maxCardBio || len(rest) < 1+n {
		return card{}, false
	}
	c.bio = string(rest[1 : 1+n]) // anything after is from a newer version
	return c, true
}

// publicID is the first 8 bytes of SHA-256 of a public key.
func publicID(pub []byte) []byte {
	sum := sha256.Sum256(pub)
	return sum[:8]
}

// fakePublicKey is a fake's public-mode key pair, derived from its name so
// a restart keeps the same publicID (and inbox) and other fakes can tell it
// is a fake. Anyone can derive it: fine for a test tool, never for a phone.
func fakePublicKey(name string) *ecdh.PrivateKey {
	seed, err := hkdf.Key(sha256.New, []byte("rainbowtag-fake-public:"+strings.ToLower(name)), nil, "", 32)
	if err != nil {
		panic(err)
	}
	priv, err := ecdh.X25519().NewPrivateKey(seed)
	if err != nil {
		panic(err)
	}
	return priv
}

func isFakeCard(c card) bool {
	return bytes.Equal(fakePublicKey(c.name).PublicKey().Bytes(), c.pub)
}

// publicDMKey is HKDF-SHA256(ikm = X25519(mine, theirs), salt =
// "rainbowtag-public", info = "rainbowtag-public-dm-v1" ‖ lower publicID ‖
// higher publicID).
func publicDMKey(mine *ecdh.PrivateKey, theirPub []byte) ([]byte, error) {
	pub, err := ecdh.X25519().NewPublicKey(theirPub)
	if err != nil {
		return nil, err
	}
	shared, err := mine.ECDH(pub)
	if err != nil {
		return nil, err
	}
	lo, hi := publicID(mine.PublicKey().Bytes()), publicID(theirPub)
	if bytes.Compare(lo, hi) > 0 {
		lo, hi = hi, lo
	}
	return hkdf.Key(sha256.New, shared, []byte("rainbowtag-public"), "rainbowtag-public-dm-v1"+string(lo)+string(hi), 32)
}

// sealPublicDM builds a public DM's wire bytes: sender public key (32) ‖
// nonce (12) ‖ ChaCha20-Poly1305(ciphertext ‖ tag), aad = messageID.
func sealPublicDM(mine *ecdh.PrivateKey, to []byte, text string) (id, data []byte, err error) {
	key, err := publicDMKey(mine, to)
	if err != nil {
		return nil, nil, err
	}
	myPub := mine.PublicKey().Bytes()
	c := chat{id: make([]byte, 8), from: publicID(myPub), to: publicID(to), timestamp: uint32(time.Now().Unix()), text: text}
	_, _ = rand.Read(c.id)
	aead, _ := chacha20poly1305.New(key)
	nonce := make([]byte, 12)
	_, _ = rand.Read(nonce)
	data = append(append([]byte{}, myPub...), nonce...)
	return c.id, aead.Seal(data, nonce, c.encode(), c.id), nil
}

// openPublicDM opens a DM addressed to us and returns it with the sender's
// public key. It checks the IDs inside: from = publicID of the prefixed key,
// to = ours, messageID = the one outside.
func openPublicDM(mine *ecdh.PrivateKey, id, data []byte) (chat, []byte, bool) {
	if len(data) < 32+12+16 {
		return chat{}, nil, false
	}
	sender := data[:32]
	key, err := publicDMKey(mine, sender)
	if err != nil {
		return chat{}, nil, false
	}
	aead, _ := chacha20poly1305.New(key)
	plain, err := aead.Open(nil, data[32:44], data[44:], id)
	if err != nil {
		return chat{}, nil, false
	}
	c, ok := decodeChat(plain)
	if !ok || !bytes.Equal(c.id, id) || !bytes.Equal(c.from, publicID(sender)) ||
		!bytes.Equal(c.to, publicID(mine.PublicKey().Bytes())) {
		return chat{}, nil, false
	}
	return c, sender, true
}

// geohash encodes a point as a geohash of `chars` characters and returns the
// cell's bounds: south, west, north, east.
func geohash(lat, lon float64, chars int) (string, [4]float64) {
	latLo, latHi, lonLo, lonHi := -90.0, 90.0, -180.0, 180.0
	var out []byte
	bit, ch, even := 0, 0, true // even bits are longitude
	for len(out) < chars {
		if even {
			mid := (lonLo + lonHi) / 2
			if lon >= mid {
				ch, lonLo = ch<<1|1, mid
			} else {
				ch, lonHi = ch<<1, mid
			}
		} else {
			mid := (latLo + latHi) / 2
			if lat >= mid {
				ch, latLo = ch<<1|1, mid
			} else {
				ch, latHi = ch<<1, mid
			}
		}
		even = !even
		if bit++; bit == 5 {
			out = append(out, geohashAlphabet[ch])
			bit, ch = 0, 0
		}
	}
	return string(out), [4]float64{latLo, lonLo, latHi, lonHi}
}

// watchCells is a point's precision-5 cell followed by its 8 neighbours:
// the cells whose centres are one cell height and/or width away from its
// own centre (longitude wraps; rows past a pole are left out).
func watchCells(lat, lon float64) (string, []string) {
	cell, box := geohash(lat, lon, geohashCells)
	h, w := box[2]-box[0], box[3]-box[1]
	cLat, cLon := (box[0]+box[2])/2, (box[1]+box[3])/2
	out := []string{cell}
	for _, dy := range []float64{-1, 0, 1} {
		for _, dx := range []float64{-1, 0, 1} {
			la, lo := cLat+dy*h, cLon+dx*w
			if la > 90 || la < -90 {
				continue
			}
			lo = math.Mod(lo+540, 360) - 180
			if n, _ := geohash(la, lo, geohashCells); !contains(out, n) {
				out = append(out, n)
			}
		}
	}
	return cell, out
}

func contains(list []string, s string) bool {
	for _, v := range list {
		if v == s {
			return true
		}
	}
	return false
}

// haversine is the distance in metres between two points.
func haversine(lat1, lon1, lat2, lon2 float64) float64 {
	const r = 6371000.0
	φ1, φ2 := lat1*math.Pi/180, lat2*math.Pi/180
	dφ, dλ := φ2-φ1, (lon2-lon1)*math.Pi/180
	a := math.Sin(dφ/2)*math.Sin(dφ/2) + math.Cos(φ1)*math.Cos(φ2)*math.Sin(dλ/2)*math.Sin(dλ/2)
	return 2 * r * math.Asin(math.Sqrt(a))
}

func bearingTo(lat1, lon1, lat2, lon2 float64) float64 {
	φ1, φ2, dλ := lat1*math.Pi/180, lat2*math.Pi/180, (lon2-lon1)*math.Pi/180
	y := math.Sin(dλ) * math.Cos(φ2)
	x := math.Cos(φ1)*math.Sin(φ2) - math.Sin(φ1)*math.Cos(φ2)*math.Cos(dλ)
	return math.Mod(math.Atan2(y, x)*180/math.Pi+360, 360)
}

type stranger struct {
	card
	id   []byte
	seen time.Time // when the server last got their card
}

// publicFake is the pretend stranger and the cards it has seen.
type publicFake struct {
	mu        sync.Mutex
	priv      *ecdh.PrivateKey
	me        card
	id        []byte
	others    map[string]stranger // by publicID hex; kept after they age out
	follow    string              // name to stand near; "" = most recent card
	anchor    *[2]float64         // `at`: stand near this spot
	near      *[2]float64         // `near`: where to look before it has a position
	pos       [2]float64
	hasPos    bool
	dist      float64
	bearing   float64
	speed     float64
	hidden    bool
	dirty     bool // the card changed: send a hello as soon as allowed
	lastHello time.Time
	sentAt    [2]int32 // rounded position in the last hello
	seenDM    map[string]bool
	sent      map[string]string // our DMs by ID, printed when the server echoes them
	outbox    []publicOut
}

type publicOut struct {
	Type  string   `json:"type"`
	Card  string   `json:"card,omitempty"`
	Cell  string   `json:"cell,omitempty"`
	Watch []string `json:"watch,omitempty"`
	To    string   `json:"to,omitempty"`
	I     string   `json:"i,omitempty"`
	D     string   `json:"d,omitempty"`
}

type publicIn struct {
	Type  string `json:"type"`
	Cards []struct {
		C string `json:"c"`
		T int64  `json:"t"`
	} `json:"cards"`
	Messages []chatWire `json:"messages"`
}

// target is the stranger we stand near: the one named by follow, else the
// most recently seen real phone with a position, else (so fakes can gather
// round one placed with `at`) the most recently seen fake. Never ourselves,
// never a card older than 3 minutes. Caller holds mu.
func (f *publicFake) target() (stranger, bool) {
	var real, fakes []stranger
	for _, s := range f.others {
		if !s.hasPos || time.Since(s.seen) > cardTTL {
			continue
		}
		switch {
		case f.follow != "":
			if strings.EqualFold(s.name, f.follow) {
				real = append(real, s)
			}
		case isFakeCard(s.card):
			fakes = append(fakes, s)
		default:
			real = append(real, s)
		}
	}
	if len(real) == 0 {
		real = fakes
	}
	if len(real) == 0 {
		return stranger{}, false
	}
	sort.Slice(real, func(i, j int) bool { return real[i].seen.After(real[j].seen) })
	return real[0], true
}

// place updates our position from the anchor or the target; with neither it
// stays where it was. Caller holds mu.
func (f *publicFake) place() {
	var lat, lon float64
	if f.anchor != nil {
		lat, lon = f.anchor[0], f.anchor[1]
	} else if t, ok := f.target(); ok {
		lat, lon = t.lat, t.lon
	} else {
		return
	}
	f.pos[0], f.pos[1] = destination(lat, lon, f.bearing, f.dist)
	f.hasPos = true
}

// hello builds our hello, or false when we don't know where to look yet.
// Caller holds mu.
func (f *publicFake) hello() (publicOut, bool) {
	f.place()
	c := f.me
	c.timestamp = uint32(time.Now().Unix())
	var cell string
	var watch []string
	switch {
	case f.hasPos:
		c.hasPos, c.lat, c.lon = true, f.pos[0], f.pos[1]
		cell, watch = watchCells(f.pos[0], f.pos[1])
		f.sentAt = [2]int32{roundCoord(f.pos[0]), roundCoord(f.pos[1])}
	case f.near != nil:
		cell, watch = watchCells(f.near[0], f.near[1]) // looking, position hidden
	default:
		return publicOut{}, false
	}
	return publicOut{Type: "hello", Card: base64.StdEncoding.EncodeToString(c.encode()), Cell: cell, Watch: watch}, true
}

// helloDue reports whether it's time for a hello. Caller holds mu.
func (f *publicFake) helloDue(now time.Time) bool {
	if f.hidden {
		return false
	}
	since := now.Sub(f.lastHello)
	if since >= helloEvery {
		return true
	}
	if since < helloMinGap {
		return false
	}
	if f.dirty {
		return true
	}
	// Moved far enough to change the rounded position on the card.
	f.place()
	return f.hasPos && f.sentAt != [2]int32{roundCoord(f.pos[0]), roundCoord(f.pos[1])}
}

// label names a stranger by publicID. Caller holds mu.
func (f *publicFake) label(id []byte) string {
	if bytes.Equal(id, f.id) {
		return "you"
	}
	if s, ok := f.others[hex.EncodeToString(id)]; ok {
		return s.name
	}
	return "someone (" + hex.EncodeToString(id[:3]) + "…)"
}

// whereIs says "120 m northeast" from us, if both have positions. Caller
// holds mu.
func (f *publicFake) whereIs(s stranger) string {
	if !s.hasPos {
		return "position hidden"
	}
	if !f.hasPos {
		return fmt.Sprintf("at %.3f,%.3f", s.lat, s.lon)
	}
	d := haversine(f.pos[0], f.pos[1], s.lat, s.lon)
	return formatMeters(d) + " " + compassName(bearingTo(f.pos[0], f.pos[1], s.lat, s.lon))
}

// status is a one-line summary. Caller holds mu.
func (f *publicFake) status() string {
	who := fmt.Sprintf("%s %s (%s)", avatars[f.me.avatar%len(avatars)], f.me.name, hex.EncodeToString(f.id))
	if f.hidden {
		return who + " is hidden. Type `show`."
	}
	f.place()
	where := fmt.Sprintf("%s %s of", formatMeters(f.dist), compassName(f.bearing))
	var s string
	switch t, ok := f.target(); {
	case f.anchor != nil:
		s = fmt.Sprintf("%s is %s %.5f,%.5f", who, where, f.anchor[0], f.anchor[1])
	case ok:
		s = fmt.Sprintf("%s is %s %s", who, where, t.name)
	case f.hasPos:
		s = fmt.Sprintf("%s stays at %.5f,%.5f (nobody to follow any more)", who, f.pos[0], f.pos[1])
	case f.near != nil:
		return fmt.Sprintf("%s is looking around %.4f,%.4f, position hidden, until someone shows up.", who, f.near[0], f.near[1])
	default:
		return who + " is waiting: it doesn't know where to look. Use `at <lat>,<lon>` to place it, or `near <lat>,<lon>` to look for someone to follow."
	}
	if f.speed > 0 {
		s += fmt.Sprintf(", walking towards it at %.1f m/s", f.speed)
	} else if f.speed < 0 {
		s += fmt.Sprintf(", walking away at %.1f m/s", -f.speed)
	}
	if f.me.bio != "" {
		s += fmt.Sprintf(`, bio "%s"`, f.me.bio)
	}
	return s + "."
}

func parseLatLon(s string) (*[2]float64, error) {
	parts := strings.Split(strings.ReplaceAll(s, " ", ""), ",")
	if len(parts) == 2 {
		lat, err1 := strconv.ParseFloat(parts[0], 64)
		lon, err2 := strconv.ParseFloat(parts[1], 64)
		if err1 == nil && err2 == nil && math.Abs(lat) <= 90 && math.Abs(lon) <= 180 {
			return &[2]float64{lat, lon}, nil
		}
	}
	return nil, errors.New("needs `lat,lon`, like 51.5007,-0.1246")
}

type publicOptions struct {
	server, name, bio, follow string
	avatar                    int
	dist, bearing             float64
	at, near                  *[2]float64
}

func runPublic(ctx context.Context, cancel context.CancelFunc, o publicOptions) {
	priv := fakePublicKey(o.name)
	f := &publicFake{
		priv:    priv,
		me:      card{pub: priv.PublicKey().Bytes(), avatar: clamp(o.avatar, 0, len(avatars)-1), name: o.name, bio: o.bio},
		id:      publicID(priv.PublicKey().Bytes()),
		others:  map[string]stranger{},
		follow:  o.follow,
		anchor:  o.at,
		near:    o.near,
		dist:    o.dist,
		bearing: o.bearing,
		seenDM:  map[string]bool{},
		sent:    map[string]string{},
	}

	wsURL, _ := url.Parse(o.server)
	wsURL.Scheme = map[string]string{"https": "wss"}[wsURL.Scheme]
	if wsURL.Scheme == "" {
		wsURL.Scheme = "ws"
	}
	wsURL.Path = "/v1/public"
	conn, _, err := websocket.Dial(ctx, wsURL.String(), nil)
	if err != nil {
		fmt.Fprintln(os.Stderr, "connect failed:", err, "(is the server running? `make server`)")
		os.Exit(1)
	}
	defer conn.CloseNow()
	conn.SetReadLimit(4 << 20) // an inbox can be a few hundred kB

	write := func(m publicOut) {
		b, _ := json.Marshal(m)
		wctx, c := context.WithTimeout(ctx, 5*time.Second)
		defer c()
		if err := conn.Write(wctx, websocket.MessageText, b); err != nil && ctx.Err() == nil {
			fmt.Println("send failed:", err)
		}
	}
	// sendHello says hello if one is due (or forced by a command).
	sendHello := func(force bool) {
		f.mu.Lock()
		now := time.Now()
		if f.hidden || !(force && now.Sub(f.lastHello) >= helloMinGap || f.helloDue(now)) {
			f.mu.Unlock()
			return
		}
		h, ok := f.hello()
		if ok {
			f.lastHello, f.dirty = now, false
		}
		f.mu.Unlock()
		if ok {
			write(h)
		}
	}
	flush := func() {
		f.mu.Lock()
		out := f.outbox
		f.outbox = nil
		f.mu.Unlock()
		for _, m := range out {
			write(m)
		}
	}
	printLines := func(lines []string) {
		if len(lines) > 0 {
			fmt.Printf("\n%s\n> ", strings.Join(lines, "\n"))
		}
	}

	fmt.Printf("Public mode as %s %s, publicID %s. Type `help` for commands.\n", avatars[f.me.avatar], f.me.name, hex.EncodeToString(f.id))

	go func() {
		for {
			_, data, err := conn.Read(ctx)
			if err != nil {
				if ctx.Err() == nil {
					fmt.Println("\ndisconnected:", err)
					cancel()
				}
				return
			}
			var m publicIn
			if json.Unmarshal(data, &m) != nil {
				continue
			}
			f.mu.Lock()
			var lines []string
			switch m.Type {
			case "cards":
				_, hadTarget := f.target()
				for _, w := range m.Cards {
					b, err := base64.StdEncoding.DecodeString(w.C)
					if err != nil {
						continue
					}
					c, ok := decodeCard(b)
					if !ok || bytes.Equal(c.pub, f.me.pub) {
						continue
					}
					id := publicID(c.pub)
					key := hex.EncodeToString(id)
					old, known := f.others[key]
					s := stranger{card: c, id: id, seen: time.UnixMilli(w.T)}
					f.others[key] = s
					if !known || time.Since(old.seen) > cardTTL || old.name != c.name || old.bio != c.bio {
						kind := ""
						if isFakeCard(c) {
							kind = " (a fake)"
						}
						lines = append(lines, fmt.Sprintf("· %s %s%s is nearby, %s: %q", avatars[c.avatar%len(avatars)], c.name, kind, f.whereIs(s), c.bio))
					}
				}
				if _, ok := f.target(); ok && !hadTarget && f.anchor == nil {
					f.dirty = true
					lines = append(lines, f.status())
				}
			case "dms":
				for _, w := range m.Messages {
					if f.seenDM[w.I] {
						continue
					}
					if line, ok := f.sent[w.I]; ok {
						f.seenDM[w.I] = true
						lines = append(lines, line) // the server's receipt
						continue
					}
					id, err1 := hex.DecodeString(w.I)
					data, err2 := base64.StdEncoding.DecodeString(w.D)
					if err1 != nil || err2 != nil {
						continue
					}
					c, sender, ok := openPublicDM(f.priv, id, data)
					if !ok {
						continue
					}
					f.seenDM[w.I] = true
					from := f.label(publicID(sender))
					when := ""
					if at := time.UnixMilli(w.T); time.Since(at) > time.Minute {
						when = at.Format("15:04") + " "
					}
					lines = append(lines, fmt.Sprintf("%s🔒 %s → you: %s", when, from, c.text))
				}
			}
			f.mu.Unlock()
			printLines(lines)
		}
	}()

	// Walk every second, and say hello when due.
	go func() {
		tick := time.NewTicker(time.Second)
		defer tick.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-tick.C:
				f.mu.Lock()
				arrived := false
				if f.speed != 0 && !f.hidden {
					f.dist = math.Max(0.5, f.dist-f.speed)
					if f.speed > 0 && f.dist <= 0.5 {
						f.speed, arrived = 0, true
					}
				}
				f.mu.Unlock()
				if arrived {
					fmt.Print("\nArrived: right next to them.\n> ")
				}
				sendHello(false)
			}
		}
	}()

	sendHello(true)
	f.mu.Lock()
	fmt.Println(f.status())
	f.mu.Unlock()

	lines := make(chan string)
	go func() {
		sc := bufio.NewScanner(os.Stdin)
		for sc.Scan() {
			lines <- sc.Text()
		}
		close(lines)
	}()

	for {
		fmt.Print("> ")
		select {
		case <-ctx.Done():
			fmt.Println()
			return
		case line, ok := <-lines:
			if !ok {
				// Stdin closed (e.g. piped commands ran out): keep
				// playing until interrupted.
				lines = nil
				continue
			}
			reply, bye, quit := f.command(line)
			if quit {
				write(publicOut{Type: "bye"})
				cancel()
				return
			}
			if reply != "" {
				fmt.Println(reply)
			}
			if bye {
				write(publicOut{Type: "bye"})
			}
			flush()
			sendHello(true)
		}
	}
}

// command runs one typed line. bye asks the caller to send a bye.
func (f *publicFake) command(line string) (reply string, bye, quit bool) {
	fields := strings.Fields(line)
	if len(fields) == 0 {
		return "", false, false
	}
	cmd, arg := strings.ToLower(fields[0]), strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(line), fields[0]))

	f.mu.Lock()
	defer f.mu.Unlock()

	num := func() (float64, error) {
		v, err := strconv.ParseFloat(arg, 64)
		if err != nil {
			return 0, fmt.Errorf("%s needs a number, like `%s 50`", cmd, cmd)
		}
		return v, nil
	}
	speed := func(sign float64) string {
		v := 1.4
		if arg != "" {
			var err error
			if v, err = num(); err != nil {
				return err.Error()
			}
		}
		f.speed = sign * v
		return ""
	}

	switch cmd {
	case "help", "?":
		return publicHelp, false, false
	case "quit", "exit", "q":
		return "", false, true
	case "d", "dist", "distance":
		v, err := num()
		if err != nil {
			return err.Error(), false, false
		}
		f.dist, f.speed, f.dirty = math.Max(0.5, v), 0, true
	case "dir", "direction":
		b, err := parseDirection(arg)
		if err != nil {
			return err.Error(), false, false
		}
		f.bearing, f.dirty = b, true
	case "walk", "w":
		if msg := speed(1); msg != "" {
			return msg, false, false
		}
	case "away":
		if msg := speed(-1); msg != "" {
			return msg, false, false
		}
	case "stop":
		f.speed = 0
	case "here":
		f.dist, f.speed, f.dirty = 0.5, 0, true
	case "at":
		p, err := parseLatLon(arg)
		if err != nil {
			return "at " + err.Error(), false, false
		}
		f.anchor, f.dirty = p, true
	case "near":
		p, err := parseLatLon(arg)
		if err != nil {
			return "near " + err.Error(), false, false
		}
		f.near, f.anchor, f.dirty = p, nil, true
	case "follow":
		f.follow, f.anchor, f.dirty = arg, nil, true
	case "bio":
		if len(arg) > maxCardBio {
			arg = truncate(arg, maxCardBio)
		}
		f.me.bio, f.dirty = arg, true
	case "avatar":
		v, err := num()
		if err != nil {
			return err.Error(), false, false
		}
		f.me.avatar, f.dirty = clamp(int(v), 0, len(avatars)-1), true
	case "hide":
		f.hidden = true
		return f.status(), true, false
	case "show":
		f.hidden, f.dirty = false, true
	case "dm":
		var to stranger
		var ok bool
		text := arg
		if strings.HasPrefix(arg, "@") {
			name, rest, _ := strings.Cut(arg[1:], " ")
			if to, ok = f.strangerNamed(name); !ok {
				return fmt.Sprintf("Nobody called %q has shown up. Type `who`.", name), false, false
			}
			text = strings.TrimSpace(rest)
		} else if to, ok = f.target(); !ok {
			return "Nobody to message yet. Use `dm @Name <text>`.", false, false
		}
		if text == "" {
			return "dm needs a message, like `dm hi` or `dm @Robin hi`", false, false
		}
		if f.hidden {
			return "Hidden: `show` first, the server only takes DMs from someone visible.", false, false
		}
		text = truncate(text, maxChatText)
		id, data, err := sealPublicDM(f.priv, to.pub, text)
		if err != nil {
			return err.Error(), false, false
		}
		hexID := hex.EncodeToString(id)
		f.sent[hexID] = fmt.Sprintf("🔒 you → %s: %s", to.name, text)
		f.outbox = append(f.outbox, publicOut{Type: "dm", To: hex.EncodeToString(to.id), I: hexID, D: base64.StdEncoding.EncodeToString(data)})
		return "", false, false // printed when the server echoes it
	case "who":
		var b strings.Builder
		list := make([]stranger, 0, len(f.others))
		for _, s := range f.others {
			list = append(list, s)
		}
		sort.Slice(list, func(i, j int) bool { return list[i].seen.After(list[j].seen) })
		if len(list) == 0 {
			b.WriteString("Nobody seen yet.\n")
		}
		f.place()
		for _, s := range list {
			age := time.Since(s.seen).Round(time.Second)
			gone := ""
			if age > cardTTL {
				gone = " (gone)"
			}
			kind := ""
			if isFakeCard(s.card) {
				kind = " · fake"
			}
			fmt.Fprintf(&b, "%s %s · %s · seen %s ago%s%s · %q\n", avatars[s.avatar%len(avatars)], s.name, f.whereIs(s), age, gone, kind, s.bio)
		}
		b.WriteString(f.status())
		return b.String(), false, false
	default:
		return fmt.Sprintf("Unknown command %q. Type `help`.", cmd), false, false
	}
	return f.status(), false, false
}

// strangerNamed finds the most recently seen stranger with this name.
// Caller holds mu.
func (f *publicFake) strangerNamed(name string) (stranger, bool) {
	var best stranger
	found := false
	for _, s := range f.others {
		if strings.EqualFold(s.name, name) && (!found || s.seen.After(best.seen)) {
			best, found = s, true
		}
	}
	return best, found
}

const publicHelp = `Public mode commands:
  at <lat>,<lon>   stand near this spot                    at 51.5007,-0.1246
  near <lat>,<lon> look for people around here, then follow the newest one
  follow <name>    stand near this person (default: the newest real phone, else a fake)
  dist <m>         stand this far from them                dist 40
  dir <where>      which side: n ne e se s sw w nw, or °   dir sw
  walk [m/s]       walk towards them (default 1.4)         walk 3
  away [m/s]       walk away from them
  stop             stop walking
  here             jump right next to them
  bio <text>       change the bio on the card              bio Here for the DJ
  avatar <0-15>    0🦊 1🐼 2🐸 3🐙 4🦁 5🐵 6🐧 7🦄 8🐯 9🐨 10🐝 11🦉 12🐳 13🐢 14🦋 15🌵
  dm <text>        direct message to the person it is near dm hi
  dm @Name <text>  direct message to someone else          dm @Robin hi
  who              everyone it has seen, with distance and age
  hide / show      stop being visible (bye) / be visible again (hello)
  quit`
