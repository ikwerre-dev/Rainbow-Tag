package main

import (
	"bytes"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/hex"
	"testing"
)

func TestRecordRoundTrip(t *testing.T) {
	key := bytes.Repeat([]byte{9}, 32)
	r := record{member: []byte{1, 2, 3, 4, 5, 6, 7, 8}, seq: 7, timestamp: 100, lat: 51.5007, lon: -0.1246, hasFix: true,
		accuracy: 5, battery: 80, avatar: 3, name: "Ada", altitude: 26.5, hasAlt: true, altAccuracy: 100,
		floor: -2, motion: motionCycling, chatKey: key}
	b := r.encode()
	if len(b) != 30+3+40 {
		t.Fatalf("length %d", len(b))
	}
	got, ok := decode(b)
	if !ok || got.altitude != 26.5 || got.altAccuracy != 100 || got.floor != -2 || got.motion != motionCycling ||
		!bytes.Equal(got.chatKey, key) || got.name != "Ada" {
		t.Fatalf("decoded %+v", got)
	}

	// A first-release record ends after the name: the new fields are unknown.
	old, ok := decode(b[:33])
	if !ok || old.hasAlt || old.altAccuracy != -1 || old.floor != noFloor || old.motion != motionUnknown || old.chatKey != nil {
		t.Fatalf("old record %+v", old)
	}
	// Bytes from a newer version are ignored.
	if _, ok := decode(append(b, 1, 2, 3)); !ok {
		t.Fatal("trailing bytes rejected")
	}
}

func newTestFake(t *testing.T, member byte) *fake {
	priv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return &fake{groupID: "6e3f1a40-7c2b-4d8e-9f51-2b7a9c0d4e10", chatKey: bytes.Repeat([]byte{1}, 32), chatPriv: priv,
		others: map[string]record{},
		me:     record{member: []byte{member, 0, 0, 0, 0, 0, 0, 0}, name: string('A' + member), chatKey: priv.PublicKey().Bytes()}}
}

func TestChatGroupAndDirect(t *testing.T) {
	a, b, c := newTestFake(t, 0), newTestFake(t, 1), newTestFake(t, 2)
	for _, f := range []*fake{a, b, c} {
		for _, o := range []*fake{a, b, c} {
			if f != o {
				f.others[hex.EncodeToString(o.me.member)] = o.me
			}
		}
	}

	w, _ := a.sealChat("hello all", nil)
	for _, f := range []*fake{a, b, c} {
		if m, dm, ok := f.openChat(w); !ok || dm || m.text != "hello all" {
			t.Fatalf("%s: group message %v %v %+v", f.me.name, ok, dm, m)
		}
	}

	w, err := b.sealChat("just you", &a.me)
	if err != nil {
		t.Fatal(err)
	}
	if m, dm, ok := a.openChat(w); !ok || !dm || m.text != "just you" || !bytes.Equal(m.from, b.me.member) {
		t.Fatalf("a: dm %v %v %+v", ok, dm, m)
	}
	if _, dm, ok := b.openChat(w); !ok || !dm {
		t.Fatal("b can't read its own dm")
	}
	if _, _, ok := c.openChat(w); ok {
		t.Fatal("c read a dm between a and b")
	}
}
