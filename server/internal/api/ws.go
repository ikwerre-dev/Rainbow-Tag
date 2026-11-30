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
	maxChatSealed = 1024
	maxSay        = 16              // messages per "say"
	sayBurst      = 10              // chat rate limit per connection: 10 at once,
	sayRefill     = 2 * time.Second // refilled over 2 s = 5 a second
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

// wireChat is one chat message: ID in hex, sealed bytes in base64, and the
// time the server accepted it in unix milliseconds (only server → client).
type wireChat struct {
	I string `json:"i"`
	D string `json:"d"`
	T int64  `json:"t,omitempty"`
}

type chatMessage struct {
	Type     string     `json:"type"`
	Messages []wireChat `json:"messages"`
}

// incoming is any client frame: "put" uses Records, "say" uses Messages.
type incoming struct {
	Type     string       `json:"type"`
	Records  []wireRecord `json:"records"`
	Messages []wireChat   `json:"messages"`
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

func chatToWire(msgs []store.Message) []wireChat {
	out := make([]wireChat, len(msgs))
	for i, m := range msgs {
		out[i] = wireChat{I: hex.EncodeToString(m.ID), D: base64.StdEncoding.EncodeToString(m.Data), T: m.Created.UnixMilli()}
	}
	return out
}

func chatFromWire(w wireChat) (store.Message, bool) {
	id, err := hex.DecodeString(w.I)
	if err != nil || len(id) != 8 {
		return store.Message{}, false
	}
	data, err := base64.StdEncoding.DecodeString(w.D)
	if err != nil || len(data) < minSealed || len(data) > maxChatSealed {
		return store.Message{}, false
	}
	return store.Message{ID: id, Data: data}, true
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
	// missed. A record or message may arrive twice; clients keep the
	// highest seq and drop message IDs they already have.
	s.hub.join(g.ID, c)
	snapshot, err := s.Store.Records(ctx, g.ID)
	if err != nil {
		s.Log.Error("ws snapshot", "err", err)
		return
	}
	history, err := s.Store.RecentMessages(ctx, g.ID)
	if err != nil {
		s.Log.Error("ws chat history", "err", err)
		return
	}
	first, _ := json.Marshal(message{Type: "records", Records: toWire(snapshot)})
	frames := [][]byte{first}
	if len(history) > 0 {
		chat, _ := json.Marshal(chatMessage{Type: "chat", Messages: chatToWire(history)})
		frames = append(frames, chat)
	}
	for _, f := range frames {
		select {
		case c.send <- f:
		case <-ctx.Done():
			return
		}
	}

	go s.writeLoop(ctx, conn, c)

	says := newRateLimiter(sayBurst, sayRefill)
	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			return
		}
		var msg incoming
		if json.Unmarshal(data, &msg) != nil {
			continue
		}
		switch msg.Type {
		case "put":
			s.put(ctx, g.ID, c, msg.Records)
		case "say":
			s.say(ctx, g.ID, msg.Messages, says)
		}
	}
}

func (s *Server) put(ctx context.Context, groupID string, c *client, wrs []wireRecord) {
	if len(wrs) > maxPutRecords {
		return
	}
	recs := make([]store.Record, 0, len(wrs))
	for _, wr := range wrs {
		if rec, ok := fromWire(wr); ok {
			recs = append(recs, rec)
		}
	}
	if len(recs) == 0 {
		return
	}
	accepted, err := s.Store.PutRecords(ctx, groupID, recs)
	if err != nil {
		s.Log.Error("ws put", "err", err)
		return
	}
	if len(accepted) > 0 {
		out, _ := json.Marshal(message{Type: "records", Records: toWire(accepted)})
		s.hub.broadcast(groupID, out, c)
	}
}

// say stores new chat messages and sends them to every connection of the
// group, the sender's included: the echo is its delivery receipt. Messages
// over the connection's rate limit are dropped.
func (s *Server) say(ctx context.Context, groupID string, wms []wireChat, limit *rateLimiter) {
	if len(wms) > maxSay {
		return
	}
	msgs := make([]store.Message, 0, len(wms))
	for _, wm := range wms {
		m, ok := chatFromWire(wm)
		if ok && limit.allow("") {
			msgs = append(msgs, m)
		}
	}
	if len(msgs) == 0 {
		return
	}
	accepted, err := s.Store.AddMessages(ctx, groupID, msgs)
	if err != nil {
		s.Log.Error("ws say", "err", err)
		return
	}
	if len(accepted) > 0 {
		out, _ := json.Marshal(chatMessage{Type: "chat", Messages: chatToWire(accepted)})
		s.hub.broadcast(groupID, out, nil)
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

// hub fans accepted records and messages out to the connections of a group.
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

// broadcast sends msg to every connection of the group except `except`
// (nil sends to all).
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
