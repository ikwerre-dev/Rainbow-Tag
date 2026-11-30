package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"sort"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/coder/websocket"

	"github.com/ikwerre-dev/Rainbow-Tag/server/internal/store"
)

// Public mode (docs/protocol.md, "Public mode"): people outside a group see
// each other's cards by geohash cell and send each other direct messages.
//
// Cards live only in memory, in publicHub: they are meant to vanish after
// 3 minutes anyway, so a restart just makes everyone invisible until their
// next hello (at most 30 s). Public DMs are kept in the Store for 48 h.
const (
	maxCard        = 200
	minCard        = 1 + 32 + 4 + 4 + 4 + 1 + 1 + 1 // version … nameLength, bioLength
	maxCardName    = 20
	maxCardBio     = 60
	maxWatch       = 9
	cellLength     = 5
	cardTTL        = 3 * time.Minute
	helloEvery     = 5 * time.Second
	minPublicDM    = 32 + minSealed // sender public key + nonce + tag
	maxPublicDM    = 1100
	publicIDLength = 8
)

// geohashAlphabet is the geohash base32 alphabet (no a, i, l, o).
const geohashAlphabet = "0123456789bcdefghjkmnpqrstuvwxyz"

type wireCard struct {
	C string `json:"c"` // base64 card
	T int64  `json:"t"` // when the server last got it, unix ms
}

// publicIn is any client frame on /v1/public.
type publicIn struct {
	Type  string   `json:"type"`
	Card  string   `json:"card"`  // hello
	Cell  string   `json:"cell"`  // hello
	Watch []string `json:"watch"` // hello
	To    string   `json:"to"`    // dm
	I     string   `json:"i"`     // dm
	D     string   `json:"d"`     // dm
}

type cardsOut struct {
	Type  string     `json:"type"`
	Cards []wireCard `json:"cards"`
}

// parseCard checks a card against the Card table and returns its public key.
// Bytes after the bio are allowed, for newer versions, within maxCard.
func parseCard(b []byte) ([]byte, bool) {
	if len(b) < minCard || len(b) > maxCard || b[0] != 1 {
		return nil, false
	}
	pub := b[1:33]
	rest := b[1+32+4+4+4+1:] // after version, key, timestamp, lat, lon, avatar
	n := int(rest[0])
	if n > maxCardName || len(rest) < 1+n+1 || !utf8.Valid(rest[1:1+n]) {
		return nil, false
	}
	rest = rest[1+n:]
	n = int(rest[0])
	if n > maxCardBio || len(rest) < 1+n || !utf8.Valid(rest[1:1+n]) {
		return nil, false
	}
	return pub, true
}

func validCell(s string) bool {
	if len(s) != cellLength {
		return false
	}
	for i := 0; i < len(s); i++ {
		if !bytes.ContainsRune([]byte(geohashAlphabet), rune(s[i])) {
			return false
		}
	}
	return true
}

// PublicID is the first 8 bytes of SHA-256 of a public-mode X25519 key.
func PublicID(publicKey []byte) []byte {
	sum := sha256.Sum256(publicKey)
	return sum[:publicIDLength]
}

func publicDMFromWire(in publicIn) (store.PublicDM, bool) {
	to, err := hex.DecodeString(in.To)
	if err != nil || len(to) != publicIDLength {
		return store.PublicDM{}, false
	}
	id, err := hex.DecodeString(in.I)
	if err != nil || len(id) != 8 {
		return store.PublicDM{}, false
	}
	data, err := base64.StdEncoding.DecodeString(in.D)
	if err != nil || len(data) < minPublicDM || len(data) > maxPublicDM {
		return store.PublicDM{}, false
	}
	return store.PublicDM{ID: id, To: to, Data: data}, true
}

func publicDMsToWire(dms []store.PublicDM) []byte {
	out := make([]wireChat, len(dms))
	for i, m := range dms {
		out[i] = wireChat{I: hex.EncodeToString(m.ID), D: base64.StdEncoding.EncodeToString(m.Data), T: m.Created.UnixMilli()}
	}
	b, _ := json.Marshal(chatMessage{Type: "dms", Messages: out})
	return b
}

// publicConn is one /v1/public connection. id and watch are guarded by the
// hub's mutex; id is nil before the first hello and after a bye.
type publicConn struct {
	*client
	id    []byte
	watch map[string]bool
}

// presence is a visible card: the latest hello of a publicID.
type presence struct {
	conn *publicConn
	card []byte
	cell string
	seen time.Time
}

// publicHub holds every public connection and every visible card, in
// memory only. Like hub it is per process.
type publicHub struct {
	mu    sync.Mutex
	now   func() time.Time
	conns map[*publicConn]struct{}
	cards map[string]*presence // by publicID
}

func newPublicHub() *publicHub {
	return &publicHub{now: time.Now, conns: map[*publicConn]struct{}{}, cards: map[string]*presence{}}
}

func (h *publicHub) join(c *publicConn) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.conns[c] = struct{}{}
}

func (h *publicHub) leave(c *publicConn) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.hideLocked(c)
	delete(h.conns, c)
}

// hide is a bye: the card stops being sent and the connection stops getting
// cards and DMs until its next hello.
func (h *publicHub) hide(c *publicConn) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.hideLocked(c)
}

func (h *publicHub) hideLocked(c *publicConn) {
	if c.id != nil {
		if p := h.cards[string(c.id)]; p != nil && p.conn == c {
			delete(h.cards, string(c.id))
		}
	}
	c.id, c.watch = nil, nil
}

// hello records a card and returns the cards frame for the sender (every
// other fresh card in its watched cells) and whether its publicID changed
// (then it needs its inbox). The card goes to every other connection that
// watches its cell.
func (h *publicHub) hello(c *publicConn, card []byte, id []byte, cell string, watch map[string]bool) ([]byte, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	now := h.now()

	changed := !bytes.Equal(c.id, id)
	if changed {
		h.hideLocked(c)
	}
	c.id, c.watch = id, watch
	h.cards[string(id)] = &presence{conn: c, card: card, cell: cell, seen: now}

	var list []*presence
	for key, p := range h.cards {
		if now.Sub(p.seen) > cardTTL {
			// Its connection is still open but has stopped saying hello.
			delete(h.cards, key)
			continue
		}
		if key != string(id) && watch[p.cell] {
			list = append(list, p)
		}
	}
	sort.Slice(list, func(i, j int) bool { return list[i].seen.Before(list[j].seen) })
	wire := make([]wireCard, len(list))
	for i, p := range list {
		wire[i] = wireCard{C: base64.StdEncoding.EncodeToString(p.card), T: p.seen.UnixMilli()}
	}
	mine, _ := json.Marshal(cardsOut{Type: "cards", Cards: wire})

	push, _ := json.Marshal(cardsOut{Type: "cards", Cards: []wireCard{{C: base64.StdEncoding.EncodeToString(card), T: now.UnixMilli()}}})
	for o := range h.conns {
		if o != c && o.id != nil && !bytes.Equal(o.id, id) && o.watch[cell] {
			o.offer(push)
		}
	}
	return mine, changed
}

// deliver sends a DMs frame to every connection whose publicID is `to`,
// except `except`.
func (h *publicHub) deliver(to []byte, frame []byte, except *publicConn) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for o := range h.conns {
		if o != except && o.id != nil && bytes.Equal(o.id, to) {
			o.offer(frame)
		}
	}
}

// hasID reports whether the connection is visible (said hello, no bye since).
func (h *publicHub) hasID(c *publicConn) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return c.id != nil
}

// offer queues a frame without blocking; a connection too slow to keep up is
// closed, as in hub.broadcast.
func (c *client) offer(msg []byte) {
	select {
	case c.send <- msg:
	default:
		c.cancel()
	}
}

func (s *Server) publicWebsocket(w http.ResponseWriter, r *http.Request) {
	// No token: public mode is open to anyone. Native clients send no
	// cookies, so the browser origin check protects nothing here either.
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: true})
	if err != nil {
		return
	}
	conn.SetReadLimit(16 << 10)

	ctx, cancel := context.WithCancel(r.Context())
	c := &publicConn{client: &client{send: make(chan []byte, 64), cancel: cancel}}
	s.pub.join(c)
	defer func() {
		cancel()
		s.pub.leave(c)
		conn.CloseNow()
	}()
	go s.writeLoop(ctx, conn, c.client)

	hellos := newRateLimiter(1, helloEvery)
	hellos.now = s.pub.now
	dms := newRateLimiter(sayBurst, sayRefill)
	dms.now = s.pub.now

	queue := func(frame []byte) bool {
		select {
		case c.send <- frame:
			return true
		case <-ctx.Done():
			return false
		}
	}

	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			return
		}
		var in publicIn
		if json.Unmarshal(data, &in) != nil {
			continue
		}
		switch in.Type {
		case "hello":
			card, err := base64.StdEncoding.DecodeString(in.Card)
			if err != nil {
				continue
			}
			pub, ok := parseCard(card)
			if !ok || !validCell(in.Cell) || len(in.Watch) > maxWatch {
				continue
			}
			watch := map[string]bool{}
			for _, cell := range in.Watch {
				if !validCell(cell) {
					ok = false
				}
				watch[cell] = true
			}
			if !ok || !hellos.allow("") {
				continue
			}
			id := PublicID(pub)
			frame, changed := s.pub.hello(c, card, id, in.Cell, watch)
			if !queue(frame) {
				return
			}
			// The inbox once per identity, not on every 30 s hello; after
			// that, DMs arrive live. Read after hello() so none is missed
			// in between (one may arrive twice; clients drop known IDs).
			if changed {
				inbox, err := s.Store.PublicInbox(ctx, id)
				if err != nil {
					s.Log.Error("public inbox", "err", err)
					return
				}
				if len(inbox) > 0 && !queue(publicDMsToWire(inbox)) {
					return
				}
			}
		case "dm":
			dm, ok := publicDMFromWire(in)
			if !ok || !s.pub.hasID(c) || !dms.allow("") {
				continue
			}
			accepted, err := s.Store.AddPublicDMs(ctx, []store.PublicDM{dm})
			if err != nil {
				s.Log.Error("public dm", "err", err)
				continue
			}
			if len(accepted) == 0 {
				// Already stored, e.g. resent after a lost receipt: only
				// the sender gets a receipt again, the recipient had it.
				dm.Created = s.pub.now()
				if !queue(publicDMsToWire([]store.PublicDM{dm})) {
					return
				}
				continue
			}
			frame := publicDMsToWire(accepted)
			s.pub.deliver(dm.To, frame, c)
			if !queue(frame) {
				return
			}
		case "bye":
			s.pub.hide(c)
		}
	}
}
