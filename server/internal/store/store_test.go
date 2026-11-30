package store

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"os"
	"testing"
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

// suite runs the same behaviour checks against every Store.
func suite(t *testing.T, s Store) {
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
}

func TestMemory(t *testing.T) { suite(t, NewMemory()) }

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
	suite(t, pg)
}
