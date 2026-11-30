// Package store keeps groups, the latest encrypted record of each member and
// the group's recent encrypted chat messages.
//
// The server never sees plaintext positions or messages. It only needs each
// record's member ID and sequence number to keep the newest one, and each
// message's ID to drop duplicates.
package store

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"math/big"
	"regexp"
	"time"
)

var (
	ErrNotFound = errors.New("not found")
	// ErrConflict means a group with this ID already exists with another key.
	ErrConflict = errors.New("group exists with a different key")
)

const (
	// GroupTTL is how long a new group lives.
	GroupTTL = 48 * time.Hour
	// ActivityTTL is the minimum time a group stays alive after a write.
	ActivityTTL = 24 * time.Hour
	// MaxMembers caps the number of records per group.
	MaxMembers = 64
	// MessageTTL is how long a chat message is kept.
	MessageTTL = 48 * time.Hour
	// RecentLimit caps how many messages RecentMessages returns.
	RecentLimit = 200
)

var codePattern = regexp.MustCompile(`^[0-9]{5}$`)

type Group struct {
	ID        string
	Code      string
	Key       []byte
	ExpiresAt time.Time
}

type Record struct {
	Member []byte // 8 bytes
	Seq    int64  // u32 range
	Data   []byte // sealed bytes, opaque to the server
}

// Message is one chat message.
type Message struct {
	ID      []byte    // 8 bytes, chosen by the sender
	Data    []byte    // sealed bytes, opaque to the server
	Created time.Time // when the server accepted it; set by AddMessages
}

type Store interface {
	// CreateGroup registers a group. It keeps g.Code when it is a valid,
	// free code and otherwise picks a new one. Calling it again with the
	// same ID and key returns the existing group.
	CreateGroup(ctx context.Context, g Group) (Group, error)
	GroupByCode(ctx context.Context, code string) (Group, error)
	GroupByID(ctx context.Context, id string) (Group, error)
	// PutRecords stores each record whose seq is newer than the stored one
	// and returns the records it accepted.
	PutRecords(ctx context.Context, groupID string, recs []Record) ([]Record, error)
	Records(ctx context.Context, groupID string) ([]Record, error)
	// AddMessages stores each message whose ID the group doesn't have yet
	// and returns the new ones, with Created set.
	AddMessages(ctx context.Context, groupID string, msgs []Message) ([]Message, error)
	// RecentMessages returns the group's last RecentLimit messages from the
	// past MessageTTL, oldest first.
	RecentMessages(ctx context.Context, groupID string) ([]Message, error)
	// DeleteExpired removes expired groups (with their records and
	// messages) and messages older than MessageTTL. It returns the number
	// of groups removed.
	DeleteExpired(ctx context.Context) (int64, error)
}

// ValidCode reports whether s is a five-digit join code.
func ValidCode(s string) bool { return codePattern.MatchString(s) }

// RandomCode returns a random five-digit code.
func RandomCode() string {
	n, err := rand.Int(rand.Reader, big.NewInt(100000))
	if err != nil {
		panic(err)
	}
	return fmt.Sprintf("%05d", n.Int64())
}
