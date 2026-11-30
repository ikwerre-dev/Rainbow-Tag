package store

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"os"
	"testing"
	"time"
)

func randomID(t *testing.T) string {
	t.Helper()
	b := make([]byte, 16)
	rand.Read(b)
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func randomKey() []byte {
	k := make([]byte, 32)
	rand.Read(k)
	return k
}

func member(n byte) []byte { return []byte{n, 0, 0, 0, 0, 0, 0, 1} }

func msgID(n int) []byte { return []byte{byte(n >> 8), byte(n), 0, 0, 0, 0, 0, 9} }

func randomBytes(n int) []byte {
	b := make([]byte, n)
	rand.Read(b)
	return b
}

// suite runs the same behaviour checks against every Store. age makes every
// message of a group look older than MessageTTL; agePublic does the same for
// the public DMs to a publicID.
func suite(t *testing.T, s Store, age func(t *testing.T, groupID string), agePublic func(t *testing.T, to []byte)) {
	ctx := context.Background()

	t.Run("create is idempotent and rejects another key", func(t *testing.T) {
		id, key := randomID(t), randomKey()
		g1, err := s.CreateGroup(ctx, Group{ID: id, Key: key, Code: RandomCode()})
		if err != nil {
			t.Fatal(err)
		}
		g2, err := s.CreateGroup(ctx, Group{ID: id, Key: key, Code: "00000"})
		if err != nil || g2.Code != g1.Code {
			t.Fatalf("second create = %v, %v; want code %s", g2.Code, err, g1.Code)
		}
		if _, err := s.CreateGroup(ctx, Group{ID: id, Key: randomKey()}); !errors.Is(err, ErrConflict) {
			t.Fatalf("other key: err = %v, want ErrConflict", err)
		}
	})

	t.Run("taken code gets replaced", func(t *testing.T) {
		code := RandomCode()
		a, err := s.CreateGroup(ctx, Group{ID: randomID(t), Key: randomKey(), Code: code})
		if err != nil {
			t.Fatal(err)
		}
		b, err := s.CreateGroup(ctx, Group{ID: randomID(t), Key: randomKey(), Code: a.Code})
		if err != nil {
			t.Fatal(err)
		}
		if b.Code == a.Code || !ValidCode(b.Code) {
			t.Fatalf("codes %s and %s; want two different valid codes", a.Code, b.Code)
		}
	})

	t.Run("lookup by code and id", func(t *testing.T) {
		id, key := randomID(t), randomKey()
		g, err := s.CreateGroup(ctx, Group{ID: id, Key: key})
		if err != nil {
			t.Fatal(err)
		}
		byCode, err := s.GroupByCode(ctx, g.Code)
		if err != nil || byCode.ID != id || !bytes.Equal(byCode.Key, key) {
			t.Fatalf("GroupByCode = %+v, %v", byCode, err)
		}
		if _, err := s.GroupByID(ctx, id); err != nil {
			t.Fatal(err)
		}
		if _, err := s.GroupByID(ctx, randomID(t)); !errors.Is(err, ErrNotFound) {
			t.Fatalf("unknown id: err = %v", err)
		}
	})

	t.Run("put keeps the highest seq", func(t *testing.T) {
		id := randomID(t)
		if _, err := s.CreateGroup(ctx, Group{ID: id, Key: randomKey()}); err != nil {
			t.Fatal(err)
		}
		acc, err := s.PutRecords(ctx, id, []Record{
			{Member: member(1), Seq: 5, Data: []byte("five")},
			{Member: member(2), Seq: 1, Data: []byte("one")},
		})
		if err != nil || len(acc) != 2 {
			t.Fatalf("first put accepted %d, err %v", len(acc), err)
		}
		acc, err = s.PutRecords(ctx, id, []Record{
			{Member: member(1), Seq: 4, Data: []byte("older")},
			{Member: member(1), Seq: 5, Data: []byte("same")},
			{Member: member(2), Seq: 2, Data: []byte("two")},
		})
		if err != nil || len(acc) != 1 || acc[0].Seq != 2 {
			t.Fatalf("second put accepted %+v, err %v; want only member 2 seq 2", acc, err)
		}
		recs, err := s.Records(ctx, id)
		if err != nil || len(recs) != 2 {
			t.Fatalf("Records = %d, %v", len(recs), err)
		}
		for _, r := range recs {
			if r.Member[0] == 1 && string(r.Data) != "five" {
				t.Fatalf("member 1 data = %q, want five", r.Data)
			}
		}
	})

	t.Run("member cap", func(t *testing.T) {
		id := randomID(t)
		if _, err := s.CreateGroup(ctx, Group{ID: id, Key: randomKey()}); err != nil {
			t.Fatal(err)
		}
		var recs []Record
		for i := 0; i < MaxMembers+5; i++ {
			recs = append(recs, Record{Member: []byte{byte(i), 1, 2, 3, 4, 5, 6, 7}, Seq: 1, Data: []byte("x")})
		}
		acc, err := s.PutRecords(ctx, id, recs)
		if err != nil || len(acc) != MaxMembers {
			t.Fatalf("accepted %d, err %v; want %d", len(acc), err, MaxMembers)
		}
		// Existing members can still update.
		acc, err = s.PutRecords(ctx, id, []Record{{Member: recs[0].Member, Seq: 2, Data: []byte("y")}})
		if err != nil || len(acc) != 1 {
			t.Fatalf("update accepted %d, err %v", len(acc), err)
		}
	})

	t.Run("put to unknown group", func(t *testing.T) {
		if _, err := s.PutRecords(ctx, randomID(t), nil); !errors.Is(err, ErrNotFound) {
			t.Fatalf("err = %v, want ErrNotFound", err)
		}
	})

	t.Run("messages drop duplicates and come back oldest first", func(t *testing.T) {
		id := randomID(t)
		if _, err := s.CreateGroup(ctx, Group{ID: id, Key: randomKey()}); err != nil {
			t.Fatal(err)
		}
		acc, err := s.AddMessages(ctx, id, []Message{{ID: msgID(1), Data: []byte("one")}, {ID: msgID(2), Data: []byte("two")}})
		if err != nil || len(acc) != 2 || acc[0].Created.IsZero() {
			t.Fatalf("first add = %+v, %v", acc, err)
		}
		acc, err = s.AddMessages(ctx, id, []Message{{ID: msgID(2), Data: []byte("again")}, {ID: msgID(3), Data: []byte("three")}})
		if err != nil || len(acc) != 1 || !bytes.Equal(acc[0].ID, msgID(3)) {
			t.Fatalf("second add = %+v, %v; want only message 3", acc, err)
		}
		recent, err := s.RecentMessages(ctx, id)
		if err != nil || len(recent) != 3 {
			t.Fatalf("RecentMessages = %d, %v", len(recent), err)
		}
		for i, want := range []string{"one", "two", "three"} {
			if string(recent[i].Data) != want {
				t.Fatalf("message %d = %q, want %q", i, recent[i].Data, want)
			}
		}
		// Another group can reuse the ID.
		other := randomID(t)
		s.CreateGroup(ctx, Group{ID: other, Key: randomKey()})
		if acc, err := s.AddMessages(ctx, other, []Message{{ID: msgID(1), Data: []byte("x")}}); err != nil || len(acc) != 1 {
			t.Fatalf("other group add = %d, %v", len(acc), err)
		}
	})

	t.Run("recent messages are capped to the newest", func(t *testing.T) {
		id := randomID(t)
		s.CreateGroup(ctx, Group{ID: id, Key: randomKey()})
		var msgs []Message
		for i := 0; i < RecentLimit+5; i++ {
			msgs = append(msgs, Message{ID: msgID(i), Data: []byte(fmt.Sprint(i))})
		}
		if _, err := s.AddMessages(ctx, id, msgs); err != nil {
			t.Fatal(err)
		}
		recent, err := s.RecentMessages(ctx, id)
		if err != nil || len(recent) != RecentLimit {
			t.Fatalf("RecentMessages = %d, %v; want %d", len(recent), err, RecentLimit)
		}
		if string(recent[0].Data) != "5" || string(recent[RecentLimit-1].Data) != fmt.Sprint(RecentLimit+4) {
			t.Fatalf("first %q last %q; want the newest %d", recent[0].Data, recent[RecentLimit-1].Data, RecentLimit)
		}
	})

	t.Run("old messages are hidden and purged", func(t *testing.T) {
		id := randomID(t)
		s.CreateGroup(ctx, Group{ID: id, Key: randomKey()})
		s.AddMessages(ctx, id, []Message{{ID: msgID(1), Data: []byte("old")}})
		age(t, id)
		if recent, err := s.RecentMessages(ctx, id); err != nil || len(recent) != 0 {
			t.Fatalf("RecentMessages = %d, %v; want none", len(recent), err)
		}
		if _, err := s.DeleteExpired(ctx); err != nil {
			t.Fatal(err)
		}
		// Purged, so the same ID is new again.
		if acc, err := s.AddMessages(ctx, id, []Message{{ID: msgID(1), Data: []byte("new")}}); err != nil || len(acc) != 1 {
			t.Fatalf("re-add after purge = %d, %v", len(acc), err)
		}
	})

	t.Run("messages to unknown group", func(t *testing.T) {
		if _, err := s.AddMessages(ctx, randomID(t), nil); !errors.Is(err, ErrNotFound) {
			t.Fatalf("add err = %v, want ErrNotFound", err)
		}
		if _, err := s.RecentMessages(ctx, randomID(t)); !errors.Is(err, ErrNotFound) {
			t.Fatalf("recent err = %v, want ErrNotFound", err)
		}
	})

	// Public DM IDs are global, so these use random IDs: a Postgres test
	// database keeps rows from earlier runs.
	t.Run("public DMs drop duplicates and go to their recipient only", func(t *testing.T) {
		alice, bob := randomBytes(8), randomBytes(8)
		ids := [][]byte{randomBytes(8), randomBytes(8), randomBytes(8)}
		acc, err := s.AddPublicDMs(ctx, []PublicDM{
			{ID: ids[0], To: alice, Data: []byte("one")},
			{ID: ids[1], To: bob, Data: []byte("for bob")},
		})
		if err != nil || len(acc) != 2 || acc[0].Created.IsZero() {
			t.Fatalf("first add = %+v, %v", acc, err)
		}
		acc, err = s.AddPublicDMs(ctx, []PublicDM{
			{ID: ids[0], To: alice, Data: []byte("again")},
			{ID: ids[1], To: alice, Data: []byte("same id, other recipient")},
			{ID: ids[2], To: alice, Data: []byte("two")},
		})
		if err != nil || len(acc) != 1 || !bytes.Equal(acc[0].ID, ids[2]) {
			t.Fatalf("second add = %+v, %v; want only the third", acc, err)
		}
		inbox, err := s.PublicInbox(ctx, alice)
		if err != nil || len(inbox) != 2 || string(inbox[0].Data) != "one" || string(inbox[1].Data) != "two" ||
			!bytes.Equal(inbox[0].To, alice) {
			t.Fatalf("alice inbox = %+v, %v; want one, two", inbox, err)
		}
		inbox, err = s.PublicInbox(ctx, bob)
		if err != nil || len(inbox) != 1 || string(inbox[0].Data) != "for bob" {
			t.Fatalf("bob inbox = %+v, %v", inbox, err)
		}
		if inbox, err := s.PublicInbox(ctx, randomBytes(8)); err != nil || len(inbox) != 0 {
			t.Fatalf("stranger inbox = %d, %v; want empty", len(inbox), err)
		}
	})

	t.Run("public inbox is capped to the newest", func(t *testing.T) {
		to := randomBytes(8)
		var dms []PublicDM
		for i := 0; i < RecentLimit+5; i++ {
			dms = append(dms, PublicDM{ID: randomBytes(8), To: to, Data: []byte(fmt.Sprint(i))})
		}
		if _, err := s.AddPublicDMs(ctx, dms); err != nil {
			t.Fatal(err)
		}
		inbox, err := s.PublicInbox(ctx, to)
		if err != nil || len(inbox) != RecentLimit {
			t.Fatalf("PublicInbox = %d, %v; want %d", len(inbox), err, RecentLimit)
		}
		if string(inbox[0].Data) != "5" || string(inbox[RecentLimit-1].Data) != fmt.Sprint(RecentLimit+4) {
			t.Fatalf("first %q last %q; want the newest %d", inbox[0].Data, inbox[RecentLimit-1].Data, RecentLimit)
		}
	})

	t.Run("old public DMs are hidden and purged", func(t *testing.T) {
		to, id := randomBytes(8), randomBytes(8)
		s.AddPublicDMs(ctx, []PublicDM{{ID: id, To: to, Data: []byte("old")}})
		agePublic(t, to)
		if inbox, err := s.PublicInbox(ctx, to); err != nil || len(inbox) != 0 {
			t.Fatalf("PublicInbox = %d, %v; want none", len(inbox), err)
		}
		if _, err := s.DeleteExpired(ctx); err != nil {
			t.Fatal(err)
		}
		if acc, err := s.AddPublicDMs(ctx, []PublicDM{{ID: id, To: to, Data: []byte("new")}}); err != nil || len(acc) != 1 {
			t.Fatalf("re-add after purge = %d, %v", len(acc), err)
		}
	})
}

func TestMemory(t *testing.T) {
	m := NewMemory()
	suite(t, m, func(t *testing.T, groupID string) {
		m.mu.Lock()
		defer m.mu.Unlock()
		for i := range m.msgs[groupID] {
			m.msgs[groupID][i].Created = m.Now().Add(-MessageTTL - time.Minute)
		}
	}, func(t *testing.T, to []byte) {
		m.mu.Lock()
		defer m.mu.Unlock()
		// Moved to the front, as the oldest, so the purge finds them.
		var old, rest []PublicDM
		for _, dm := range m.pubDMs {
			if bytes.Equal(dm.To, to) {
				dm.Created = m.Now().Add(-PublicDMTTL - time.Minute)
				old = append(old, dm)
			} else {
				rest = append(rest, dm)
			}
		}
		m.pubDMs = append(old, rest...)
	})
}

func TestPostgres(t *testing.T) {
	url := os.Getenv("RAINBOWTAG_TEST_DATABASE_URL")
	if url == "" {
		t.Skip("RAINBOWTAG_TEST_DATABASE_URL not set; run `make db-up test-db`")
	}
	pg, err := NewPostgres(context.Background(), url)
	if err != nil {
		t.Fatal(err)
	}
	defer pg.Close()
	suite(t, pg, func(t *testing.T, groupID string) {
		if _, err := pg.pool.Exec(context.Background(), `
			UPDATE messages SET created_at = now() - interval '49 hours'
			WHERE group_id = $1::uuid`, groupID); err != nil {
			t.Fatal(err)
		}
	}, func(t *testing.T, to []byte) {
		if _, err := pg.pool.Exec(context.Background(), `
			UPDATE public_dms SET created_at = now() - interval '49 hours'
			WHERE recipient = $1`, to); err != nil {
			t.Fatal(err)
		}
	})
}
