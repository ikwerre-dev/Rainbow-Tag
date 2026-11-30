package api

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/ikwerre-dev/Rainbow-Tag/server/internal/store"
)

func newTestServer(t *testing.T) (*Server, *httptest.Server) {
	t.Helper()
	s := New(store.NewMemory(), slog.New(slog.NewTextHandler(io.Discard, nil)))
	ts := httptest.NewServer(s.Handler())
	t.Cleanup(ts.Close)
	return s, ts
}

type testGroup struct {
	id   string
	key  []byte
	code string
}

func createGroup(t *testing.T, ts *httptest.Server, code string) testGroup {
	t.Helper()
	b := make([]byte, 16)
	rand.Read(b)
	g := testGroup{id: fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]), key: make([]byte, 32)}
	rand.Read(g.key)
	body, _ := json.Marshal(map[string]string{"id": g.id, "key": base64.StdEncoding.EncodeToString(g.key), "code": code})
	res, err := http.Post(ts.URL+"/v1/groups", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		t.Fatalf("create status %d", res.StatusCode)
	}
	var out groupJSON
	json.NewDecoder(res.Body).Decode(&out)
	g.code = out.Code
	return g
}

func TestCreateAndLookup(t *testing.T) {
	_, ts := newTestServer(t)
	g := createGroup(t, ts, "12345")
	if g.code != "12345" {
		t.Fatalf("code = %s, want 12345", g.code)
	}

	res, err := http.Get(ts.URL + "/v1/groups/12345")
	if err != nil {
		t.Fatal(err)
	}
	var out groupJSON
	json.NewDecoder(res.Body).Decode(&out)
	res.Body.Close()
	if res.StatusCode != 200 || out.ID != g.id || out.Key != base64.StdEncoding.EncodeToString(g.key) {
		t.Fatalf("lookup = %d %+v", res.StatusCode, out)
	}

	res, _ = http.Get(ts.URL + "/v1/groups/99999")
	res.Body.Close()
	if res.StatusCode != 404 {
		t.Fatalf("unknown code status %d, want 404", res.StatusCode)
	}
}

func TestCreateRejectsBadInput(t *testing.T) {
	_, ts := newTestServer(t)
	for _, body := range []string{
		`not json`,
		`{"id":"nope","key":"` + base64.StdEncoding.EncodeToString(make([]byte, 32)) + `"}`,
		`{"id":"6e3f1a40-7c2b-4d8e-9f51-2b7a9c0d4e10","key":"c2hvcnQ="}`,
	} {
		res, err := http.Post(ts.URL+"/v1/groups", "application/json", strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode != 400 {
			t.Errorf("body %q: status %d, want 400", body, res.StatusCode)
		}
	}
}

func TestLookupRateLimit(t *testing.T) {
	s, ts := newTestServer(t)
	s.lookups = newRateLimiter(3, time.Hour)
	for i := 0; i < 3; i++ {
		res, _ := http.Get(ts.URL + "/v1/groups/00001")
		res.Body.Close()
	}
	res, _ := http.Get(ts.URL + "/v1/groups/00001")
	res.Body.Close()
	if res.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("status %d, want 429", res.StatusCode)
	}
}

func dial(t *testing.T, ts *httptest.Server, g testGroup, token string) (*websocket.Conn, *http.Response, error) {
	t.Helper()
	url := "ws" + strings.TrimPrefix(ts.URL, "http") + "/v1/ws?group=" + g.id + "&token=" + token
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	return websocket.Dial(ctx, url, nil)
}

func read(t *testing.T, c *websocket.Conn) message {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_, data, err := c.Read(ctx)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	var m message
	if err := json.Unmarshal(data, &m); err != nil {
		t.Fatal(err)
	}
	return m
}

func put(t *testing.T, c *websocket.Conn, recs ...wireRecord) {
	t.Helper()
	data, _ := json.Marshal(message{Type: "put", Records: recs})
	if err := c.Write(context.Background(), websocket.MessageText, data); err != nil {
		t.Fatal(err)
	}
}

func sealed(s string) string {
	return base64.StdEncoding.EncodeToString([]byte(s + strings.Repeat(".", minSealed)))
}

func TestWebSocketRejectsBadToken(t *testing.T) {
	_, ts := newTestServer(t)
	g := createGroup(t, ts, "")
	_, res, err := dial(t, ts, g, "deadbeef")
	if err == nil {
		t.Fatal("dial with bad token succeeded")
	}
	if res == nil || res.StatusCode != http.StatusUnauthorized {
		t.Fatalf("response %v, want 401", res)
	}
}

func TestWebSocketRelay(t *testing.T) {
	_, ts := newTestServer(t)
	g := createGroup(t, ts, "")
	token := WSToken(g.key, g.id)

	a, _, err := dial(t, ts, g, token)
	if err != nil {
		t.Fatal(err)
	}
	defer a.CloseNow()
	if m := read(t, a); m.Type != "records" || len(m.Records) != 0 {
		t.Fatalf("a snapshot = %+v, want empty", m)
	}

	b, _, err := dial(t, ts, g, token)
	if err != nil {
		t.Fatal(err)
	}
	defer b.CloseNow()
	read(t, b) // empty snapshot

	put(t, a, wireRecord{M: "0102030405060708", S: 7, D: sealed("seven")})
	if m := read(t, b); len(m.Records) != 1 || m.Records[0].S != 7 {
		t.Fatalf("b got %+v, want seq 7", m)
	}

	// An older record is dropped and not relayed; the next newer one is.
	put(t, a, wireRecord{M: "0102030405060708", S: 3, D: sealed("three")})
	put(t, a, wireRecord{M: "0102030405060708", S: 8, D: sealed("eight")})
	if m := read(t, b); len(m.Records) != 1 || m.Records[0].S != 8 {
		t.Fatalf("b got %+v, want seq 8", m)
	}

	// A new connection gets the latest table as its snapshot.
	c, _, err := dial(t, ts, g, token)
	if err != nil {
		t.Fatal(err)
	}
	defer c.CloseNow()
	if m := read(t, c); len(m.Records) != 1 || m.Records[0].S != 8 {
		t.Fatalf("c snapshot = %+v, want seq 8", m)
	}
}

// Must match GroupKeys.wsToken in the iOS app (RecordTests).
func TestWSTokenFixture(t *testing.T) {
	got := WSToken(bytes.Repeat([]byte{7}, 32), "6e3f1a40-7c2b-4d8e-9f51-2b7a9c0d4e10")
	if want := "2d2907693c1c9bb84a4fff0d190f4a871c6cd9358bf5b3695099bff9ad221343"; got != want {
		t.Fatalf("WSToken = %s, want %s", got, want)
	}
}

// peer reads a connection's frames in the background, because a Read that
// times out closes the connection and some tests wait for silence.
type peer struct {
	conn   *websocket.Conn
	frames chan incoming
}

func dialPeer(t *testing.T, ts *httptest.Server, g testGroup) *peer {
	t.Helper()
	c, _, err := dial(t, ts, g, WSToken(g.key, g.id))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.CloseNow() })
	p := &peer{conn: c, frames: make(chan incoming, 64)}
	go func() {
		defer close(p.frames)
		for {
			_, data, err := c.Read(context.Background())
			if err != nil {
				return
			}
			var m incoming
			json.Unmarshal(data, &m)
			p.frames <- m
		}
	}()
	return p
}

func (p *peer) next(t *testing.T) incoming {
	t.Helper()
	select {
	case m, ok := <-p.frames:
		if !ok {
			t.Fatal("connection closed")
		}
		return m
	case <-time.After(3 * time.Second):
		t.Fatal("no frame")
	}
	return incoming{}
}

// chat reads the next frame, which must be a "chat" one.
func (p *peer) chat(t *testing.T) []wireChat {
	t.Helper()
	m := p.next(t)
	if m.Type != "chat" {
		t.Fatalf("frame %+v, want chat", m)
	}
	return m.Messages
}

// quiet fails if a frame arrives within a short wait.
func (p *peer) quiet(t *testing.T) {
	t.Helper()
	select {
	case m := <-p.frames:
		t.Fatalf("unexpected frame %+v", m)
	case <-time.After(200 * time.Millisecond):
	}
}

func (p *peer) say(t *testing.T, msgs ...wireChat) {
	t.Helper()
	data, _ := json.Marshal(incoming{Type: "say", Messages: msgs})
	if err := p.conn.Write(context.Background(), websocket.MessageText, data); err != nil {
		t.Fatal(err)
	}
}

func chatID(n int) string { return fmt.Sprintf("%016x", n) }

func TestChat(t *testing.T) {
	_, ts := newTestServer(t)
	g := createGroup(t, ts, "")

	a := dialPeer(t, ts, g)
	if m := a.next(t); m.Type != "records" {
		t.Fatalf("first frame %+v, want records", m)
	}
	a.quiet(t) // no chat history yet

	b := dialPeer(t, ts, g)
	b.next(t)

	// A new message reaches everyone, the sender included.
	before := time.Now().UnixMilli()
	a.say(t, wireChat{I: chatID(1), D: sealed("hello")})
	for name, p := range map[string]*peer{"a": a, "b": b} {
		got := p.chat(t)
		if len(got) != 1 || got[0].I != chatID(1) || got[0].D != sealed("hello") || got[0].T < before {
			t.Fatalf("%s got %+v", name, got)
		}
	}

	// A duplicate ID is ignored; bad input is dropped.
	a.say(t, wireChat{I: chatID(1), D: sealed("again")})
	a.say(t,
		wireChat{I: "0011", D: sealed("short id")},
		wireChat{I: "zz11223344556677", D: sealed("not hex")},
		wireChat{I: chatID(2), D: "not base64!"},
		wireChat{I: chatID(3), D: base64.StdEncoding.EncodeToString(make([]byte, minSealed-1))},
		wireChat{I: chatID(4), D: base64.StdEncoding.EncodeToString(make([]byte, maxChatSealed+1))},
	)
	var tooMany []wireChat
	for i := 0; i < maxSay+1; i++ {
		tooMany = append(tooMany, wireChat{I: chatID(100 + i), D: sealed("x")})
	}
	a.say(t, tooMany...)
	b.quiet(t)

	// A new connection gets the records, then the history oldest first.
	a.say(t, wireChat{I: chatID(5), D: sealed("second")})
	b.chat(t)
	c := dialPeer(t, ts, g)
	if m := c.next(t); m.Type != "records" {
		t.Fatalf("first frame %+v, want records", m)
	}
	if got := c.chat(t); len(got) != 2 || got[0].I != chatID(1) || got[1].I != chatID(5) {
		t.Fatalf("history = %+v, want messages 1 and 5", got)
	}
}

func TestChatRateLimit(t *testing.T) {
	_, ts := newTestServer(t)
	g := createGroup(t, ts, "")
	a := dialPeer(t, ts, g)
	a.next(t)

	// 16 at once: only the burst of 10 gets through.
	var msgs []wireChat
	for i := 0; i < maxSay; i++ {
		msgs = append(msgs, wireChat{I: chatID(i), D: sealed("x")})
	}
	a.say(t, msgs...)
	if got := a.chat(t); len(got) != sayBurst {
		t.Fatalf("accepted %d, want %d", len(got), sayBurst)
	}
	a.say(t, wireChat{I: chatID(99), D: sealed("x")})
	a.quiet(t)

	// 200 ms later at 5 a second, the bucket holds one again.
	a.say(t, wireChat{I: chatID(100), D: sealed("x")})
	if got := a.chat(t); len(got) != 1 || got[0].I != chatID(100) {
		t.Fatalf("after refill got %+v", got)
	}
}
