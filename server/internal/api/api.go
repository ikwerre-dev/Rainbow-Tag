// Package api serves the Rainbow Tag HTTP and WebSocket endpoints.
package api

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/ikwerre-dev/Rainbow-Tag/server/internal/store"
)

var uuidPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

type Server struct {
	Store store.Store
	Log   *slog.Logger
	// TrustProxy reads the client IP from X-Forwarded-For.
	TrustProxy bool

	hub     *hub
	pub     *publicHub
	lookups *rateLimiter
}

func New(s store.Store, log *slog.Logger) *Server {
	return &Server{
		Store:   s,
		Log:     log,
		hub:     newHub(),
		pub:     newPublicHub(),
		lookups: newRateLimiter(20, time.Minute),
	}
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.Write([]byte("ok"))
	})
	mux.HandleFunc("POST /v1/groups", s.createGroup)
	mux.HandleFunc("GET /v1/groups/{code}", s.lookupGroup)
	mux.HandleFunc("GET /v1/ws", s.websocket)
	mux.HandleFunc("GET /v1/public", s.publicWebsocket)
	return mux
}

type groupJSON struct {
	ID        string    `json:"id,omitempty"`
	Key       string    `json:"key,omitempty"`
	Code      string    `json:"code"`
	ExpiresAt time.Time `json:"expiresAt"`
}

func (s *Server) createGroup(w http.ResponseWriter, r *http.Request) {
	var req struct {
		ID   string `json:"id"`
		Key  string `json:"key"`
		Code string `json:"code"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "invalid JSON")
		return
	}
	key, err := base64.StdEncoding.DecodeString(req.Key)
	if !uuidPattern.MatchString(req.ID) || err != nil || len(key) != 32 {
		httpError(w, http.StatusBadRequest, "id must be a UUID and key 32 bytes of base64")
		return
	}
	g, err := s.Store.CreateGroup(r.Context(), store.Group{ID: strings.ToLower(req.ID), Key: key, Code: req.Code})
	if errors.Is(err, store.ErrConflict) {
		httpError(w, http.StatusConflict, "group exists with a different key")
		return
	}
	if err != nil {
		s.internal(w, "create group", err)
		return
	}
	writeJSON(w, http.StatusOK, groupJSON{Code: g.Code, ExpiresAt: g.ExpiresAt})
}

func (s *Server) lookupGroup(w http.ResponseWriter, r *http.Request) {
	if !s.lookups.allow(s.clientIP(r)) {
		httpError(w, http.StatusTooManyRequests, "too many lookups, try again in a minute")
		return
	}
	code := r.PathValue("code")
	if !store.ValidCode(code) {
		httpError(w, http.StatusNotFound, "no group with that code")
		return
	}
	g, err := s.Store.GroupByCode(r.Context(), code)
	if errors.Is(err, store.ErrNotFound) {
		httpError(w, http.StatusNotFound, "no group with that code")
		return
	}
	if err != nil {
		s.internal(w, "lookup group", err)
		return
	}
	writeJSON(w, http.StatusOK, groupJSON{
		ID:        g.ID,
		Key:       base64.StdEncoding.EncodeToString(g.Key),
		Code:      g.Code,
		ExpiresAt: g.ExpiresAt,
	})
}

// WSToken is the token a member presents to open the group's WebSocket.
func WSToken(key []byte, groupID string) string {
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte("rainbowtag-ws-v1:" + groupID))
	return hex.EncodeToString(mac.Sum(nil))
}

func (s *Server) clientIP(r *http.Request) string {
	if s.TrustProxy {
		if fwd := r.Header.Get("X-Forwarded-For"); fwd != "" {
			return strings.TrimSpace(strings.Split(fwd, ",")[0])
		}
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

func (s *Server) internal(w http.ResponseWriter, what string, err error) {
	s.Log.Error(what, "err", err)
	httpError(w, http.StatusInternalServerError, "internal error")
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

func httpError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]string{"error": msg})
}
