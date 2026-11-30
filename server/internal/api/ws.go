package api

import (
	"context"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"math"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"

	"github.com/ikwerre-dev/Rainbow-Tag/server/internal/store"
)

const (
	maxSealed     = 256
	minSealed     = 12 + 16 // nonce + tag
	maxPutRecords = 128
	pingEvery     = 30 * time.Second
	writeTimeout  = 10 * time.Second
)

type wireRecord struct {
	M string `json:"m"`
	S int64  `json:"s"`
	D string `json:"d"`
}

type message struct {
	Type    string       `json:"type"`
	Records []wireRecord `json:"records"`
}

func toWire(recs []store.Record) []wireRecord {
	out := make([]wireRecord, len(recs))
	for i, r := range recs {
		out[i] = wireRecord{M: hex.EncodeToString(r.Member), S: r.Seq, D: base64.StdEncoding.EncodeToString(r.Data)}
	}
	return out
}

func fromWire(w wireRecord) (store.Record, bool) {
	member, err := hex.DecodeString(w.M)
	if err != nil || len(member) != 8 || w.S < 0 || w.S > math.MaxUint32 {
		return store.Record{}, false
	}
	data, err := base64.StdEncoding.DecodeString(w.D)
	if err != nil || len(data) < minSealed || len(data) > maxSealed {
		return store.Record{}, false
	}
	return store.Record{Member: member, Seq: w.S, Data: data}, true
}

func (s *Server) websocket(w http.ResponseWriter, r *http.Request) {
	groupID := strings.ToLower(r.URL.Query().Get("group"))
	token := r.URL.Query().Get("token")
	if !uuidPattern.MatchString(groupID) {
		httpError(w, http.StatusBadRequest, "group must be a UUID")
		return
	}
	g, err := s.Store.GroupByID(r.Context(), groupID)
	if errors.Is(err, store.ErrNotFound) {
		httpError(w, http.StatusNotFound, "unknown group")
		return
	}
	if err != nil {
		s.internal(w, "ws group", err)
		return
	}
	if subtle.ConstantTimeCompare([]byte(token), []byte(WSToken(g.Key, g.ID))) != 1 {
		httpError(w, http.StatusUnauthorized, "bad token")
		return
	}

	// Native clients authenticate with the token, not cookies, so the
	// browser origin check doesn't protect anything here.
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: true})
	if err != nil {
		return
	}
	conn.SetReadLimit(64 << 10)

	ctx, cancel := context.WithCancel(r.Context())
	c := &client{send: make(chan []byte, 64), cancel: cancel}
	defer func() {
		cancel()
		s.hub.leave(g.ID, c)
		conn.CloseNow()
	}()

	// Join before reading the snapshot so no write between the two is
	// missed. A record may arrive twice; clients keep the highest seq.
	s.hub.join(g.ID, c)
	snapshot, err := s.Store.Records(ctx, g.ID)
	if err != nil {
		s.Log.Error("ws snapshot", "err", err)
		return
	}
	first, _ := json.Marshal(message{Type: "records", Records: toWire(snapshot)})
	select {
	case c.send <- first:
	case <-ctx.Done():
		return
	}

	go s.writeLoop(ctx, conn, c)

	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			return
		}
		var msg message
		if json.Unmarshal(data, &msg) != nil || msg.Type != "put" || len(msg.Records) > maxPutRecords {
			continue
		}
		recs := make([]store.Record, 0, len(msg.Records))
		for _, wr := range msg.Records {
			if rec, ok := fromWire(wr); ok {
				recs = append(recs, rec)
			}
		}
		if len(recs) == 0 {
			continue
		}
		accepted, err := s.Store.PutRecords(ctx, g.ID, recs)
		if err != nil {
			s.Log.Error("ws put", "err", err)
			continue
		}
		if len(accepted) > 0 {
			out, _ := json.Marshal(message{Type: "records", Records: toWire(accepted)})
			s.hub.broadcast(g.ID, out, c)
		}
	}
}

func (s *Server) writeLoop(ctx context.Context, conn *websocket.Conn, c *client) {
	ticker := time.NewTicker(pingEvery)
	defer ticker.Stop()
	defer c.cancel()
	for {
		select {
		case <-ctx.Done():
			return
		case msg := <-c.send:
			wctx, cancel := context.WithTimeout(ctx, writeTimeout)
			err := conn.Write(wctx, websocket.MessageText, msg)
			cancel()
			if err != nil {
				return
			}
		case <-ticker.C:
			pctx, cancel := context.WithTimeout(ctx, writeTimeout)
			err := conn.Ping(pctx)
			cancel()
			if err != nil {
				return
			}
		}
	}
}

type client struct {
	send   chan []byte
	cancel context.CancelFunc
}

// hub fans accepted records out to the other connections of a group.
// It is in-process; running several server instances needs Postgres
// LISTEN/NOTIFY or similar in front of it.
type hub struct {
	mu     sync.Mutex
	groups map[string]map[*client]struct{}
}

func newHub() *hub { return &hub{groups: map[string]map[*client]struct{}{}} }

func (h *hub) join(group string, c *client) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.groups[group] == nil {
		h.groups[group] = map[*client]struct{}{}
	}
	h.groups[group][c] = struct{}{}
}

func (h *hub) leave(group string, c *client) {
	h.mu.Lock()
	defer h.mu.Unlock()
	delete(h.groups[group], c)
	if len(h.groups[group]) == 0 {
		delete(h.groups, group)
	}
}

func (h *hub) broadcast(group string, msg []byte, except *client) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for c := range h.groups[group] {
		if c == except {
			continue
		}
		select {
		case c.send <- msg:
		default:
			// Too slow to keep up: drop it. It gets a fresh snapshot
			// when it reconnects.
			c.cancel()
		}
	}
}
