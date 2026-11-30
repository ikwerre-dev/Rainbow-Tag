package main

import (
	"bytes"
	"crypto/ecdh"
	"encoding/binary"
	"encoding/hex"
	"math"
	"testing"
)

func TestCardRoundTrip(t *testing.T) {
	pub := bytes.Repeat([]byte{5}, 32)
	c := card{pub: pub, timestamp: 100, lat: 51.50074, lon: -0.12456, hasPos: true, avatar: 4, name: "Zoe", bio: "Here for the DJ"}
	b := c.encode()
	if len(b) != 1+32+4+4+4+1+1+3+1+15 {
		t.Fatalf("length %d", len(b))
	}
	// Rounded to 0.001°, in degrees × 1e7.
	if lat, lon := int32(binary.LittleEndian.Uint32(b[37:])), int32(binary.LittleEndian.Uint32(b[41:])); lat != 515010000 || lon != -1250000 {
		t.Fatalf("lat %d lon %d, want 515010000 -1250000", lat, lon)
	}
	got, ok := decodeCard(append(b, 9, 9)) // trailing bytes from a newer version
	if !ok || got.name != "Zoe" || got.bio != "Here for the DJ" || got.avatar != 4 || !got.hasPos ||
		math.Abs(got.lat-51.501) > 1e-9 || !bytes.Equal(got.pub, pub) {
		t.Fatalf("decoded %+v", got)
	}
	c.hasPos = false
	if got, ok := decodeCard(c.encode()); !ok || got.hasPos {
		t.Fatalf("hidden card decoded %+v", got)
	}
	if _, ok := decodeCard(b[:len(b)-1]); ok {
		t.Fatal("truncated card accepted")
	}
}

func TestGeohash(t *testing.T) {
	for _, tc := range []struct {
		lat, lon float64
		want     string
	}{
		{57.64911, 10.40744, "u4pru"}, // the Wikipedia example, u4pruydqqvj
		{42.6, -5.6, "ezs42"},
		{51.5007, -0.1246, "gcpuv"},
		{-33.8688, 151.2093, "r3gx2"},
	} {
		if got, _ := geohash(tc.lat, tc.lon, 5); got != tc.want {
			t.Errorf("geohash(%v, %v) = %s, want %s", tc.lat, tc.lon, got, tc.want)
		}
	}

	cell, watch := watchCells(51.5007, -0.1246)
	// From the lookup-table neighbour algorithm (latlon-geohash).
	want := []string{"gcpus", "gcput", "gcpuu", "gcpuv", "gcpuw", "gcpuy", "gcpvh", "gcpvj", "gcpvn"}
	if cell != "gcpuv" || len(watch) != 9 || watch[0] != cell {
		t.Fatalf("watchCells = %s %v", cell, watch)
	}
	for _, w := range want {
		if !contains(watch, w) {
			t.Fatalf("watch %v lacks %s", watch, w)
		}
	}

	// Across the antimeridian, longitude wraps.
	_, watch = watchCells(0.01, 179.99)
	if len(watch) != 9 {
		t.Fatalf("antimeridian watch %v", watch)
	}
	// At the pole the row past it is left out.
	if _, watch = watchCells(89.99, 0); len(watch) != 6 {
		t.Fatalf("pole watch %v, want 6 cells", watch)
	}
}

func TestPublicDM(t *testing.T) {
	a, b, c := fakePublicKey("Ann"), fakePublicKey("Ben"), fakePublicKey("Cat")
	id, data, err := sealPublicDM(b, a.PublicKey().Bytes(), "hi Ann")
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(data[:32], b.PublicKey().Bytes()) {
		t.Fatal("not prefixed with the sender's key")
	}
	m, sender, ok := openPublicDM(a, id, data)
	if !ok || m.text != "hi Ann" || !bytes.Equal(sender, b.PublicKey().Bytes()) ||
		!bytes.Equal(m.from, publicID(b.PublicKey().Bytes())) || !bytes.Equal(m.to, publicID(a.PublicKey().Bytes())) {
		t.Fatalf("a opened %v %+v", ok, m)
	}
	if _, _, ok := openPublicDM(c, id, data); ok {
		t.Fatal("c opened a dm for a")
	}
	if _, _, ok := openPublicDM(a, []byte("otherid!"), data); ok {
		t.Fatal("opened with another message ID")
	}
	// Another key in front: from no longer matches, and the key is wrong.
	forged := append(append([]byte{}, c.PublicKey().Bytes()...), data[32:]...)
	if _, _, ok := openPublicDM(a, id, forged); ok {
		t.Fatal("opened with a swapped sender key")
	}
}

func TestFakeRecognised(t *testing.T) {
	k := fakePublicKey("Zoe")
	if !isFakeCard(card{pub: k.PublicKey().Bytes(), name: "zoe"}) {
		t.Fatal("fake not recognised")
	}
	if isFakeCard(card{pub: k.PublicKey().Bytes(), name: "Ann"}) {
		t.Fatal("a renamed key passed as a fake")
	}
}

// Fixture for the iOS app: X25519 private keys of 32 × 0x01 and 32 × 0x02.
func TestPublicKeyFixture(t *testing.T) {
	a, _ := ecdh.X25519().NewPrivateKey(bytes.Repeat([]byte{1}, 32))
	b, _ := ecdh.X25519().NewPrivateKey(bytes.Repeat([]byte{2}, 32))
	ka, err := publicDMKey(a, b.PublicKey().Bytes())
	if err != nil {
		t.Fatal(err)
	}
	kb, _ := publicDMKey(b, a.PublicKey().Bytes())
	if !bytes.Equal(ka, kb) {
		t.Fatal("the two sides derive different keys")
	}
	for name, c := range map[string][2]string{
		"public key A": {hex.EncodeToString(a.PublicKey().Bytes()), "a4e09292b651c278b9772c569f5fa9bb13d906b46ab68c9df9dc2b4409f8a209"},
		"publicID A":   {hex.EncodeToString(publicID(a.PublicKey().Bytes())), "1a92f23852dc908d"},
		"publicID B":   {hex.EncodeToString(publicID(b.PublicKey().Bytes())), "cfa570c653bd212b"},
		"DM key":       {hex.EncodeToString(ka), "fd8c1c57f1bb10f31d26b6aa3e36319df41691dc8854b9a17f4a6b12be92cac9"},
	} {
		if c[0] != c[1] {
			t.Errorf("%s = %s, want %s", name, c[0], c[1])
		}
	}
}
