// Package store keeps groups, the latest encrypted record of each member,
// the group's recent encrypted chat messages and public-mode direct messages.
//
// The server never sees plaintext positions or messages. It only needs each
// record's member ID and sequence number to keep the newest one, and each
// message's ID to drop duplicates. Public direct messages also carry their
// recipient's publicID in the clear, so the server can deliver them.
//
// Public-mode cards (who is visible where) are not stored here: they live
// only in the API server's memory and are gone after a restart, which is
// fine because they are dropped after 3 minutes anyway.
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
	// RecentLimit caps how many messages RecentMessages and PublicInbox
	// return.
	RecentLimit = 200
	// PublicDMTTL is how long a public direct message is kept.
	PublicDMTTL = 48 * time.Hour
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

// PublicDM is one public-mode direct message. Message IDs are unique across
// all public DMs, whoever they are for.
type PublicDM struct {
	ID      []byte    // 8 bytes, chosen by the sender
	To      []byte    // recipient's publicID, 8 bytes
	Data    []byte    // sealed bytes, opaque to the server
	Created time.Time // when the server accepted it; set by AddPublicDMs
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
	// AddPublicDMs stores each public DM whose ID isn't stored yet and
	// returns the new ones, with Created set.
	AddPublicDMs(ctx context.Context, dms []PublicDM) ([]PublicDM, error)
	// PublicInbox returns the last RecentLimit public DMs to this publicID
	// from the past PublicDMTTL, oldest first.
	PublicInbox(ctx context.Context, to []byte) ([]PublicDM, error)
	// DeleteExpired removes expired groups (with their records and
	// messages), messages older than MessageTTL and public DMs older than
	// PublicDMTTL. It returns the number of groups removed.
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
