package api

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// Cells for the tests: two neighbours in London and one far away.
const (
	cellA   = "gcpvj"
	cellB   = "gcpvn" // north of gcpvj
	cellFar = "u0000"
)

// fakeClock lets tests skip the 5 s hello limit and the 3 min card age.
type fakeClock struct{ off atomic.Int64 }

func (c *fakeClock) now() time.Time          { return time.Now().Add(time.Duration(c.off.Load())) }
func (c *fakeClock) advance(d time.Duration) { c.off.Add(int64(d)) }

func newPublicServer(t *testing.T) (*httptest.Server, *fakeClock) {
	t.Helper()
	s, ts := newTestServer(t)
	clock := &fakeClock{}
	s.pub.now = clock.now
	return ts, clock
}

func testCard(pub []byte, name, bio string) []byte {
	b := []byte{1}
	b = append(b, pub...)
	b = binary.LittleEndian.AppendUint32(b, uint32(time.Now().Unix()))
	lat, lon := int32(515010000), int32(-1250000) // 51.501, -0.125
	b = binary.LittleEndian.AppendUint32(b, uint32(lat))
	b = binary.LittleEndian.AppendUint32(b, uint32(lon))
	b = append(b, 3, byte(len(name)))
	b = append(b, name...)
	b = append(b, byte(len(bio)))
	return append(b, bio...)
}

// publicFrame is any server frame on /v1/public.
type publicFrame struct {
	Type     string     `json:"type"`
	Cards    []wireCard `json:"cards"`
	Messages []wireChat `json:"messages"`
}

type publicPeer struct {
	conn   *websocket.Conn
	frames chan publicFrame
	pub    []byte
	id     string // publicID hex
	name   string
}

func dialPublic(t *testing.T, ts *httptest.Server, name string) *publicPeer {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	c, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(ts.URL, "http")+"/v1/public", nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.CloseNow() })
	p := &publicPeer{conn: c, frames: make(chan publicFrame, 64), pub: make([]byte, 32), name: name}
	rand.Read(p.pub)
	p.id = hex.EncodeToString(PublicID(p.pub))
	go func() {
		defer close(p.frames)
		for {
			_, data, err := c.Read(context.Background())
			if err != nil {
				return
			}
			var m publicFrame
			json.Unmarshal(data, &m)
			p.frames <- m
		}
	}()
	return p
}

func (p *publicPeer) send(t *testing.T, v any) {
	t.Helper()
	data, _ := json.Marshal(v)
	if err := p.conn.Write(context.Background(), websocket.MessageText, data); err != nil {
		t.Fatal(err)
	}
}

func (p *publicPeer) hello(t *testing.T, cell string, watch ...string) {
	t.Helper()
	p.send(t, publicIn{Type: "hello", Card: base64.StdEncoding.EncodeToString(testCard(p.pub, p.name, "hi")), Cell: cell, Watch: watch})
}

func (p *publicPeer) next(t *testing.T, typ string) publicFrame {
	t.Helper()
	select {
	case m, ok := <-p.frames:
		if !ok {
			t.Fatal("connection closed")
		}
		if m.Type != typ {
			t.Fatalf("%s got %+v, want %s", p.name, m, typ)
		}
		return m
	case <-time.After(3 * time.Second):
		t.Fatalf("%s: no %s frame", p.name, typ)
	}
	return publicFrame{}
}

func (p *publicPeer) quiet(t *testing.T) {
	t.Helper()
	select {
	case m := <-p.frames:
		t.Fatalf("%s: unexpected frame %+v", p.name, m)
	case <-time.After(200 * time.Millisecond):
	}
}

// names reads the names out of a cards frame.
func names(t *testing.T, m publicFrame) []string {
	t.Helper()
	var out []string
	for _, c := range m.Cards {
		b, err := base64.StdEncoding.DecodeString(c.C)
		if err != nil {
			t.Fatal(err)
		}
		n := int(b[46]) // after version, key, timestamp, lat, lon, avatar
		out = append(out, string(b[47:47+n]))
	}
	return out
}

func TestPublicCards(t *testing.T) {
	ts, clock := newPublicServer(t)

	a := dialPublic(t, ts, "Ann")
	a.hello(t, cellA, cellA, cellB)
	if m := a.next(t, "cards"); len(m.Cards) != 0 {
		t.Fatalf("a's first cards = %v, want none", names(t, m))
	}

	// B, a cell north, watching both: sees A, and A is told about B.
	b := dialPublic(t, ts, "Ben")
	b.hello(t, cellB, cellA, cellB)
	if got := names(t, b.next(t, "cards")); len(got) != 1 || got[0] != "Ann" {
		t.Fatalf("b sees %v, want Ann", got)
	}
	if got := names(t, a.next(t, "cards")); len(got) != 1 || got[0] != "Ben" {
		t.Fatalf("a pushed %v, want Ben", got)
	}

	// Far away C sees nobody, and nobody hears of C.
	c := dialPublic(t, ts, "Cat")
	c.hello(t, cellFar, cellFar)
	if m := c.next(t, "cards"); len(m.Cards) != 0 {
		t.Fatalf("c sees %v, want nobody", names(t, m))
	}
	a.quiet(t)
	b.quiet(t)

	// An updated card is pushed to the watchers only, never to itself.
	clock.advance(helloEvery)
	b.hello(t, cellB, cellA, cellB)
	if got := names(t, b.next(t, "cards")); len(got) != 1 {
		t.Fatalf("b's cards %v", got)
	}
	if got := names(t, a.next(t, "cards")); len(got) != 1 || got[0] != "Ben" {
		t.Fatalf("a pushed %v, want Ben", got)
	}
	c.quiet(t)
	b.quiet(t)

	// After a bye, A is neither shown nor told about others.
	a.send(t, publicIn{Type: "bye"})
	time.Sleep(50 * time.Millisecond)
	d := dialPublic(t, ts, "Dot")
	d.hello(t, cellA, cellA, cellB)
	if got := names(t, d.next(t, "cards")); len(got) != 1 || got[0] != "Ben" {
		t.Fatalf("d sees %v, want Ben only", got)
	}
	a.quiet(t)
	b.next(t, "cards") // Dot

	// Disconnecting hides too.
	b.conn.Close(websocket.StatusNormalClosure, "")
	time.Sleep(50 * time.Millisecond)
	e := dialPublic(t, ts, "Eve")
	e.hello(t, cellA, cellA, cellB)
	if got := names(t, e.next(t, "cards")); len(got) != 1 || got[0] != "Dot" {
		t.Fatalf("e sees %v, want Dot only", got)
	}

	// A card not refreshed for 3 minutes is no longer sent.
	clock.advance(cardTTL + time.Second)
	f := dialPublic(t, ts, "Fay")
	f.hello(t, cellA, cellA, cellB)
	if m := f.next(t, "cards"); len(m.Cards) != 0 {
		t.Fatalf("f sees %v, want nobody", names(t, m))
	}
}

func TestPublicHelloValidation(t *testing.T) {
	ts, _ := newPublicServer(t)
	pub := make([]byte, 32)
	good := testCard(pub, "Ann", "Here for the DJ")
	b64 := base64.StdEncoding.EncodeToString
	nine := []string{cellA, cellA, cellA, cellA, cellA, cellA, cellA, cellA, cellA}
	for name, in := range map[string]publicIn{
		"not base64":     {Card: "!!", Cell: cellA},
		"too long":       {Card: b64(append(good, make([]byte, maxCard)...)), Cell: cellA},
		"version 2":      {Card: b64(append([]byte{2}, good[1:]...)), Cell: cellA},
		"truncated":      {Card: b64(good[:len(good)-1]), Cell: cellA},
		"short":          {Card: b64(good[:40]), Cell: cellA},
		"long name":      {Card: b64(testCard(pub, strings.Repeat("x", 21), "")), Cell: cellA},
		"long bio":       {Card: b64(testCard(pub, "Ann", strings.Repeat("x", 61))), Cell: cellA},
		"bad utf8":       {Card: b64(testCard(pub, "\xff", "")), Cell: cellA},
		"cell letter":    {Card: b64(good), Cell: "gcpva"},
		"cell upper":     {Card: b64(good), Cell: "GCPVJ"},
		"cell short":     {Card: b64(good), Cell: "gcpv"},
		"cell long":      {Card: b64(good), Cell: "gcpvjj"},
		"bad watch":      {Card: b64(good), Cell: cellA, Watch: []string{cellA, "gcpvl"}},
		"10 watches":     {Card: b64(good), Cell: cellA, Watch: append(nine, cellB)},
		"no card at all": {Cell: cellA},
	} {
		t.Run(name, func(t *testing.T) {
			p := dialPublic(t, ts, "x")
			in.Type = "hello"
			p.send(t, in)
			p.quiet(t)
		})
	}

	// The limits themselves are fine, and bytes after the bio are allowed.
	p := dialPublic(t, ts, "x")
	card := append(testCard(pub, strings.Repeat("é", 10), strings.Repeat("b", 60)), 7, 7)
	p.send(t, publicIn{Type: "hello", Card: b64(card), Cell: cellA, Watch: nine})
	p.next(t, "cards")
}

func TestPublicHelloRateLimit(t *testing.T) {
	ts, clock := newPublicServer(t)
	a := dialPublic(t, ts, "Ann")
	a.hello(t, cellA, cellA)
	a.next(t, "cards")
	a.hello(t, cellA, cellA)
	a.quiet(t)
	clock.advance(helloEvery)
	a.hello(t, cellA, cellA)
	a.next(t, "cards")
}

func sealedDM(s string) string {
	return base64.StdEncoding.EncodeToString([]byte(s + strings.Repeat(".", minPublicDM)))
}

func (p *publicPeer) dm(t *testing.T, to *publicPeer, id int, text string) {
	t.Helper()
	p.send(t, publicIn{Type: "dm", To: to.id, I: chatID(id), D: sealedDM(text)})
}

func TestPublicDMs(t *testing.T) {
	ts, clock := newPublicServer(t)
	a := dialPublic(t, ts, "Ann")
	a.hello(t, cellA, cellA)
	a.next(t, "cards")
	b := dialPublic(t, ts, "Ben")
	b.hello(t, cellFar, cellFar) // DMs don't depend on cells
	b.next(t, "cards")
	c := dialPublic(t, ts, "Cat")
	c.hello(t, cellA, cellA)
	c.next(t, "cards")
	a.next(t, "cards") // Cat

	// Delivered to the recipient, echoed to the sender, nobody else.
	before := time.Now().UnixMilli()
	b.dm(t, a, 1, "hello")
	for _, p := range []*publicPeer{a, b} {
		m := p.next(t, "dms")
		if len(m.Messages) != 1 || m.Messages[0].I != chatID(1) || m.Messages[0].D != sealedDM("hello") || m.Messages[0].T < before {
			t.Fatalf("%s got %+v", p.name, m)
		}
	}
	c.quiet(t)

	// A duplicate: a receipt for the sender only.
	b.dm(t, a, 1, "hello")
	b.next(t, "dms")
	a.quiet(t)

	// Bad DMs are dropped.
	b64 := base64.StdEncoding.EncodeToString
	for _, in := range []publicIn{
		{To: "0011", I: chatID(2), D: sealedDM("x")},
		{To: strings.Repeat("z", 16), I: chatID(2), D: sealedDM("x")},
		{To: a.id, I: "0011", D: sealedDM("x")},
		{To: a.id, I: chatID(2), D: "not base64!"},
		{To: a.id, I: chatID(2), D: b64(make([]byte, minPublicDM-1))},
		{To: a.id, I: chatID(2), D: b64(make([]byte, maxPublicDM+1))},
	} {
		in.Type = "dm"
		b.send(t, in)
	}
	b.quiet(t)
	a.quiet(t)

	// Without a hello (or after a bye) a connection can't send.
	x := dialPublic(t, ts, "X")
	x.dm(t, a, 3, "anonymous")
	x.quiet(t)
	b.send(t, publicIn{Type: "bye"})
	b.dm(t, a, 4, "after bye")
	b.quiet(t)
	a.quiet(t)

	// A hidden recipient gets nothing live, and the inbox on its next hello.
	a.send(t, publicIn{Type: "bye"})
	c.dm(t, a, 5, "while hidden")
	c.next(t, "dms")
	a.quiet(t)

	// A new connection with A's card gets its inbox, oldest first, after
	// the cards.
	a2 := dialPublic(t, ts, "Ann")
	a2.pub, a2.id = a.pub, a.id
	a2.hello(t, cellA, cellA)
	if got := names(t, a2.next(t, "cards")); len(got) != 1 || got[0] != "Cat" {
		t.Fatalf("a2 cards %v, want Cat", got)
	}
	m := a2.next(t, "dms")
	if len(m.Messages) != 2 || m.Messages[0].I != chatID(1) || m.Messages[1].I != chatID(5) {
		t.Fatalf("inbox %+v, want messages 1 and 5", m.Messages)
	}
	c.next(t, "cards") // Ann again

	// Both of A's connections get new DMs once both said hello.
	clock.advance(helloEvery)
	a.send(t, publicIn{Type: "hello", Card: base64.StdEncoding.EncodeToString(testCard(a.pub, "Ann", "hi")), Cell: cellA, Watch: []string{cellA}})
	a.next(t, "cards")
	a.next(t, "dms")   // its inbox, as a new identity on that connection
	c.next(t, "cards") // Ann's refreshed card
	c.dm(t, a, 6, "to both")
	c.next(t, "dms")
	for _, p := range []*publicPeer{a, a2} {
		if m := p.next(t, "dms"); len(m.Messages) != 1 || m.Messages[0].I != chatID(6) {
			t.Fatalf("%s got %+v", p.name, m)
		}
	}
	// The same publicID's other connection is not shown its own card.
	a.quiet(t)
	a2.quiet(t)
}

func TestPublicDMRateLimit(t *testing.T) {
	ts, clock := newPublicServer(t)
	a := dialPublic(t, ts, "Ann")
	a.hello(t, cellA, cellA)
	a.next(t, "cards")
	b := dialPublic(t, ts, "Ben")
	b.hello(t, cellFar, cellFar)
	b.next(t, "cards")

	for i := 0; i < sayBurst+2; i++ {
		b.dm(t, a, i, "x")
	}
	for i := 0; i < sayBurst; i++ {
		if m := a.next(t, "dms"); m.Messages[0].I != chatID(i) {
			t.Fatalf("dm %d = %+v", i, m)
		}
		b.next(t, "dms")
	}
	a.quiet(t)
	b.quiet(t)

	// 200 ms later at 5 a second, the bucket holds one again.
	clock.advance(sayRefill / sayBurst)
	b.dm(t, a, 99, "x")
	if m := a.next(t, "dms"); m.Messages[0].I != chatID(99) {
		t.Fatalf("after refill got %+v", m)
	}
}

func TestPublicIDFixture(t *testing.T) {
	// Must match the iOS app: SHA-256 of 32 bytes of 7, first 8 bytes.
	got := hex.EncodeToString(PublicID(bytes.Repeat([]byte{7}, 32)))
	if want := "4bb06f8e4e3a7715"; got != want {
		t.Fatalf("PublicID = %s, want %s", got, want)
	}
}
