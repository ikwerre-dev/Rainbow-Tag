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
