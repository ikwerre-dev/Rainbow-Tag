// Command rainbowtag-fake joins a group by its 5-digit code and pretends to
// be a friend, so the app (on a phone or in the Simulator) can be tested
// from a terminal. It reads your phone's position from the group and stands
// wherever you tell it: a distance and a direction from you. It can walk
// towards you, go silent, or change name, avatar and battery.
//
//	go run ./cmd/rainbowtag-fake -code 04821 -name Ada
//
// Type `help` once it's running. It talks to the server only, so the app
// sees it "via internet"; Bluetooth, mesh and UWB can't be faked this way.
package main

import (
	"bufio"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"math"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"golang.org/x/crypto/chacha20poly1305"
)

var avatars = []string{"🦊", "🐼", "🐸", "🐙", "🦁", "🐵", "🐧", "🦄", "🐯", "🐨", "🐝", "🦉", "🐳", "🐢", "🦋", "🌵"}

var compass = map[string]float64{
	"n": 0, "north": 0, "ne": 45, "northeast": 45, "e": 90, "east": 90, "se": 135, "southeast": 135,
	"s": 180, "south": 180, "sw": 225, "southwest": 225, "w": 270, "west": 270, "nw": 315, "northwest": 315,
}

// record is one member's state, as in docs/protocol.md.
type record struct {
	member    []byte
	seq       uint32
	timestamp uint32
	lat, lon  float64
	hasFix    bool
	accuracy  uint16
	battery   int // -1 = unknown
	avatar    int
	name      string
}

func (r record) encode() []byte {
	b := []byte{1}
	b = append(b, r.member...)
	b = binary.LittleEndian.AppendUint32(b, r.seq)
	b = binary.LittleEndian.AppendUint32(b, r.timestamp)
	if r.hasFix {
		b = binary.LittleEndian.AppendUint32(b, uint32(int32(math.Round(r.lat*1e7))))
		b = binary.LittleEndian.AppendUint32(b, uint32(int32(math.Round(r.lon*1e7))))
	} else {
		b = binary.LittleEndian.AppendUint32(b, uint32(0x80000000)) // INT32_MIN
		b = binary.LittleEndian.AppendUint32(b, 0)
	}
	b = binary.LittleEndian.AppendUint16(b, r.accuracy)
	if r.battery < 0 {
		b = append(b, 255)
	} else {
		b = append(b, byte(r.battery))
	}
	b = append(b, byte(r.avatar))
	name := []byte(r.name)
	for len(name) > 20 { // trim to 20 bytes without splitting a character
		rs := []rune(string(name))
		name = []byte(string(rs[:len(rs)-1]))
	}
	b = append(b, byte(len(name)))
	return append(b, name...)
}

func decode(b []byte) (record, bool) {
	if len(b) < 1+8+4+4+4+4+2+1+1+1 || b[0] != 1 {
		return record{}, false
	}
	r := record{member: b[1:9]}
	r.seq = binary.LittleEndian.Uint32(b[9:])
	r.timestamp = binary.LittleEndian.Uint32(b[13:])
	lat := int32(binary.LittleEndian.Uint32(b[17:]))
	lon := int32(binary.LittleEndian.Uint32(b[21:]))
	r.hasFix = lat != math.MinInt32
	r.lat, r.lon = float64(lat)/1e7, float64(lon)/1e7
	r.accuracy = binary.LittleEndian.Uint16(b[25:])
	r.battery = int(b[27])
	if r.battery == 255 {
		r.battery = -1
	}
	r.avatar = int(b[28])
	n := int(b[29])
	if len(b) < 30+n {
		return record{}, false
	}
	r.name = string(b[30 : 30+n])
	return r, true
}

func aad(member []byte, seq uint32) []byte {
	return binary.LittleEndian.AppendUint32(append([]byte{}, member...), seq)
}

type wire struct {
	M string `json:"m"`
	S int64  `json:"s"`
	D string `json:"d"`
}

type message struct {
	Type    string `json:"type"`
	Records []wire `json:"records"`
}

// fake is the pretend friend and what it knows about the group.
type fake struct {
	mu      sync.Mutex
	key     []byte
	me      record
	others  map[string]record
	follow  string // name of the member to stand near; "" = first with a fix
	dist    float64
	bearing float64
	speed   float64 // m/s towards them; negative walks away
	silent  bool
	noGPS   bool
	anchor  *[2]float64 // manual anchor when nobody has a fix
	lastFix [2]float64
}

func (f *fake) seal(r record) wire {
	aead, _ := chacha20poly1305.New(f.key)
	nonce := make([]byte, 12)
	_, _ = rand.Read(nonce)
	sealed := aead.Seal(nonce, nonce, r.encode(), aad(r.member, r.seq))
	return wire{M: hex.EncodeToString(r.member), S: int64(r.seq), D: base64.StdEncoding.EncodeToString(sealed)}
}

func (f *fake) open(w wire) (record, bool) {
	member, err := hex.DecodeString(w.M)
	if err != nil || len(member) != 8 {
		return record{}, false
	}
	sealed, err := base64.StdEncoding.DecodeString(w.D)
	if err != nil || len(sealed) < 28 {
		return record{}, false
	}
	aead, _ := chacha20poly1305.New(f.key)
	plain, err := aead.Open(nil, sealed[:12], sealed[12:], aad(member, uint32(w.S)))
	if err != nil {
		return record{}, false
	}
	r, ok := decode(plain)
	if !ok || hex.EncodeToString(r.member) != w.M || r.seq != uint32(w.S) {
		return record{}, false
	}
	return r, true
}

// target is the member we stand near. Caller holds mu.
func (f *fake) target() (record, bool) {
	var list []record
	for _, r := range f.others {
		if r.hasFix && (f.follow == "" || strings.EqualFold(r.name, f.follow)) {
			list = append(list, r)
		}
	}
	if len(list) == 0 {
		return record{}, false
	}
	sort.Slice(list, func(i, j int) bool { return list[i].timestamp > list[j].timestamp })
	return list[0], true
}

// next builds our next record. Caller holds mu.
func (f *fake) next() record {
	f.me.seq++
	f.me.timestamp = uint32(time.Now().Unix())
	f.me.hasFix = false
	if f.noGPS {
		return f.me
	}
	var lat, lon float64
	if f.anchor != nil {
		lat, lon = f.anchor[0], f.anchor[1]
	} else if t, ok := f.target(); ok {
		lat, lon = t.lat, t.lon
	} else {
		return f.me
	}
	f.me.lat, f.me.lon = destination(lat, lon, f.bearing, f.dist)
	f.me.hasFix = true
	f.me.accuracy = 5
	f.lastFix = [2]float64{f.me.lat, f.me.lon}
	return f.me
}

// destination moves `meters` from a point along a compass bearing.
func destination(lat, lon, bearing, meters float64) (float64, float64) {
	const r = 6371000.0
	φ1, λ1, θ, δ := lat*math.Pi/180, lon*math.Pi/180, bearing*math.Pi/180, meters/r
	φ2 := math.Asin(math.Sin(φ1)*math.Cos(δ) + math.Cos(φ1)*math.Sin(δ)*math.Cos(θ))
	λ2 := λ1 + math.Atan2(math.Sin(θ)*math.Sin(δ)*math.Cos(φ1), math.Cos(δ)-math.Sin(φ1)*math.Sin(φ2))
	return φ2 * 180 / math.Pi, λ2 * 180 / math.Pi
}

func compassName(deg float64) string {
	names := []string{"north", "northeast", "east", "southeast", "south", "southwest", "west", "northwest"}
	return names[int(math.Mod(deg+22.5+360, 360)/45)%8]
}

func formatMeters(m float64) string {
	if m < 1 {
		return "< 1 m"
	}
	if m < 1000 {
		return fmt.Sprintf("%.0f m", m)
	}
	return fmt.Sprintf("%.1f km", m/1000)
}

// status is a one-line summary. Caller holds mu.
func (f *fake) status() string {
	who := fmt.Sprintf("%s %s", avatars[f.me.avatar%len(avatars)], f.me.name)
	switch {
	case f.silent:
		return who + " is silent (the app will show Signal lost after 2 min). Type `resume`."
	case f.noGPS:
		return who + " is sending no position."
	}
	where := fmt.Sprintf("%s %s of", formatMeters(f.dist), compassName(f.bearing))
	var near string
	if f.anchor != nil {
		near = fmt.Sprintf("%.5f,%.5f", f.anchor[0], f.anchor[1])
	} else if t, ok := f.target(); ok {
		near = t.name + "'s phone"
	} else {
		return who + " is waiting: no phone in the group has a GPS fix yet. Use `at <lat>,<lon>` to place it by hand."
	}
	s := fmt.Sprintf("%s is %s %s", who, where, near)
	if f.speed > 0 {
		s += fmt.Sprintf(", walking towards it at %.1f m/s", f.speed)
	} else if f.speed < 0 {
		s += fmt.Sprintf(", walking away at %.1f m/s", -f.speed)
	}
	return s + "."
}

func main() {
	code := flag.String("code", "", "the group's 5-digit code (required)")
	server := flag.String("server", "http://localhost:8080", "server URL")
	name := flag.String("name", "Ada", "nickname")
	avatar := flag.Int("avatar", 0, "avatar index 0-15 (0 🦊, 1 🐼, 2 🐸, 3 🐙, 4 🦁 …)")
	dist := flag.Float64("dist", 150, "metres from your phone")
	dir := flag.String("dir", "ne", "direction from your phone: n, ne, e, … or degrees")
	battery := flag.Int("battery", 80, "battery percent, -1 for unknown")
	follow := flag.String("follow", "", "stand near the member with this name (default: whoever has a GPS fix)")
	flag.Parse()
	if *code == "" {
		fmt.Fprintln(os.Stderr, "usage: rainbowtag-fake -code 04821 [-name Ada] [-dist 150] [-dir ne]")
		os.Exit(2)
	}
	bearing, err := parseDirection(*dir)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}

	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt)
	defer cancel()

	groupID, key, err := lookup(ctx, *server, *code)
	if err != nil {
		fmt.Fprintln(os.Stderr, "join failed:", err)
		os.Exit(1)
	}

	// Same name in the same group = same member, so restarting doesn't
	// leave a ghost behind. Seq starts at the clock so it always increases.
	sum := sha256.Sum256([]byte("rainbowtag-fake:" + groupID + ":" + strings.ToLower(*name)))
	f := &fake{
		key:     key,
		others:  map[string]record{},
		follow:  *follow,
		dist:    *dist,
		bearing: bearing,
		me: record{
			member:  sum[:8],
			seq:     uint32(time.Now().Unix()),
			battery: *battery,
			avatar:  clamp(*avatar, 0, len(avatars)-1),
			name:    *name,
		},
	}

	mac := hmac.New(sha256.New, key)
	mac.Write([]byte("rainbowtag-ws-v1:" + groupID))
	wsURL, _ := url.Parse(*server)
	wsURL.Scheme = map[string]string{"https": "wss"}[wsURL.Scheme]
	if wsURL.Scheme == "" {
		wsURL.Scheme = "ws"
	}
	wsURL.Path = "/v1/ws"
	wsURL.RawQuery = url.Values{"group": {groupID}, "token": {hex.EncodeToString(mac.Sum(nil))}}.Encode()

	conn, _, err := websocket.Dial(ctx, wsURL.String(), nil)
	if err != nil {
		fmt.Fprintln(os.Stderr, "connect failed:", err)
		os.Exit(1)
	}
	defer conn.CloseNow()

	fmt.Printf("Joined group %s as %s %s. Type `help` for commands.\n", *code, avatars[f.me.avatar], f.me.name)

	send := func() {
		f.mu.Lock()
		if f.silent {
			f.mu.Unlock()
			return
		}
		w := f.seal(f.next())
		f.mu.Unlock()
		b, _ := json.Marshal(message{Type: "put", Records: []wire{w}})
		wctx, c := context.WithTimeout(ctx, 5*time.Second)
		defer c()
		if err := conn.Write(wctx, websocket.MessageText, b); err != nil && ctx.Err() == nil {
			fmt.Println("send failed:", err)
		}
	}

	// Read the group's records to learn where the phones are.
	go func() {
		announced := map[string]bool{}
		for {
			_, data, err := conn.Read(ctx)
			if err != nil {
				if ctx.Err() == nil {
					fmt.Println("\ndisconnected:", err)
					cancel()
				}
				return
			}
			var m message
			if json.Unmarshal(data, &m) != nil || m.Type != "records" {
				continue
			}
			f.mu.Lock()
			hadTarget := false
			if _, ok := f.target(); ok {
				hadTarget = true
			}
			for _, w := range m.Records {
				r, ok := f.open(w)
				if !ok || hex.EncodeToString(r.member) == hex.EncodeToString(f.me.member) {
					continue
				}
				if old, ok := f.others[w.M]; ok && old.seq >= r.seq {
					continue
				}
				f.others[w.M] = r
				if !announced[w.M] {
					announced[w.M] = true
					fmt.Printf("\n· %s %s is in the group\n> ", avatars[r.avatar%len(avatars)], r.name)
				}
			}
			_, hasTarget := f.target()
			line := ""
			if hasTarget && !hadTarget {
				line = f.status()
			}
			f.mu.Unlock()
			if line != "" {
				fmt.Printf("\n%s\n> ", line)
				go send()
			}
		}
	}()

	// Publish every 2 s, and walk.
	go func() {
		tick := time.NewTicker(2 * time.Second)
		defer tick.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-tick.C:
				f.mu.Lock()
				arrived := false
				if f.speed != 0 && !f.silent {
					f.dist = math.Max(0.5, f.dist-f.speed*2)
					if f.speed > 0 && f.dist <= 0.5 {
						f.speed, arrived = 0, true
					}
				}
				f.mu.Unlock()
				if arrived {
					fmt.Print("\nArrived: right next to you.\n> ")
				}
				send()
			}
		}
	}()

	send()
	f.mu.Lock()
	fmt.Println(f.status())
	f.mu.Unlock()

	lines := make(chan string)
	go func() {
		sc := bufio.NewScanner(os.Stdin)
		for sc.Scan() {
			lines <- sc.Text()
		}
		close(lines)
	}()

	for {
		fmt.Print("> ")
		select {
		case <-ctx.Done():
			fmt.Println()
			return
		case line, ok := <-lines:
			if !ok {
				cancel()
				return
			}
			reply, quit := f.command(line)
			if quit {
				cancel()
				return
			}
			if reply != "" {
				fmt.Println(reply)
			}
			send()
		}
	}
}

// command runs one typed line and returns what to print.
func (f *fake) command(line string) (string, bool) {
	fields := strings.Fields(line)
	if len(fields) == 0 {
		return "", false
	}
	cmd, arg := strings.ToLower(fields[0]), strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(line), fields[0]))

	f.mu.Lock()
	defer f.mu.Unlock()

	num := func() (float64, error) {
		v, err := strconv.ParseFloat(arg, 64)
		if err != nil {
			return 0, fmt.Errorf("%s needs a number, like `%s 50`", cmd, cmd)
		}
		return v, nil
	}

	switch cmd {
	case "help", "?":
		return help, false
	case "quit", "exit", "q":
		return "", true
	case "d", "dist", "distance":
		v, err := num()
		if err != nil {
			return err.Error(), false
		}
		f.dist, f.speed = math.Max(0.5, v), 0
	case "dir", "direction":
		b, err := parseDirection(arg)
		if err != nil {
			return err.Error(), false
		}
		f.bearing = b
	case "walk", "w":
		v := 1.4
		if arg != "" {
			var err error
			if v, err = num(); err != nil {
				return err.Error(), false
			}
		}
		f.speed = v
	case "away":
		v := 1.4
		if arg != "" {
			var err error
			if v, err = num(); err != nil {
				return err.Error(), false
			}
		}
		f.speed = -v
	case "stop":
		f.speed = 0
	case "here":
		f.dist, f.speed = 0.5, 0
	case "name":
		if arg == "" {
			return "name needs a nickname, like `name Bob`", false
		}
		f.me.name = arg
	case "avatar":
		v, err := num()
		if err != nil {
			return err.Error(), false
		}
		f.me.avatar = clamp(int(v), 0, len(avatars)-1)
	case "battery":
		if arg == "none" {
			f.me.battery = -1
			break
		}
		v, err := num()
		if err != nil {
			return err.Error(), false
		}
		f.me.battery = clamp(int(v), 0, 100)
	case "silent", "off":
		f.silent = true
	case "resume", "on":
		f.silent = false
	case "nogps":
		f.noGPS = true
	case "gps":
		f.noGPS = false
	case "follow":
		f.follow, f.anchor = arg, nil
	case "at":
		parts := strings.Split(strings.ReplaceAll(arg, " ", ""), ",")
		if len(parts) != 2 {
			return "at needs `lat,lon`, like `at 51.5007,-0.1246`", false
		}
		lat, err1 := strconv.ParseFloat(parts[0], 64)
		lon, err2 := strconv.ParseFloat(parts[1], 64)
		if err1 != nil || err2 != nil {
			return "at needs `lat,lon`, like `at 51.5007,-0.1246`", false
		}
		f.anchor = &[2]float64{lat, lon}
	case "who":
		var b strings.Builder
		if len(f.others) == 0 {
			b.WriteString("Nobody else in the group yet.\n")
		}
		for _, r := range f.others {
			fix := "no GPS fix"
			if r.hasFix {
				fix = fmt.Sprintf("%.5f,%.5f", r.lat, r.lon)
			}
			age := time.Since(time.Unix(int64(r.timestamp), 0)).Round(time.Second)
			fmt.Fprintf(&b, "%s %s · %s · seen %s ago\n", avatars[r.avatar%len(avatars)], r.name, fix, age)
		}
		b.WriteString(f.status())
		return b.String(), false
	default:
		return fmt.Sprintf("Unknown command %q. Type `help`.", cmd), false
	}
	return f.status(), false
}

const help = `Commands:
  dist <m>        stand this far from your phone          dist 40
  dir <where>     which side: n ne e se s sw w nw, or °    dir sw
  walk [m/s]      walk towards you (default 1.4)          walk 3
  away [m/s]      walk away from you                      away
  stop            stop walking
  here            jump right next to you
  name <text>     change nickname                         name Bob
  avatar <0-15>   0🦊 1🐼 2🐸 3🐙 4🦁 5🐵 6🐧 7🦄 8🐯 9🐨 10🐝 11🦉 12🐳 13🐢 14🦋 15🌵
  battery <0-100> or "battery none"
  silent / resume stop sending (the app shows "Signal lost" after 2 min)
  nogps / gps     send no position / send it again
  follow <name>   stand near this member instead of the first with GPS
  at <lat>,<lon>  stand near this spot instead of a phone (e.g. no GPS in the Simulator)
  who             everyone in the group
  quit`

func parseDirection(s string) (float64, error) {
	s = strings.ToLower(strings.TrimSpace(s))
	if b, ok := compass[s]; ok {
		return b, nil
	}
	if v, err := strconv.ParseFloat(strings.TrimSuffix(s, "°"), 64); err == nil {
		return math.Mod(math.Mod(v, 360)+360, 360), nil
	}
	return 0, errors.New("direction must be n, ne, e, se, s, sw, w, nw or degrees, like `dir ne` or `dir 120`")
}

func lookup(ctx context.Context, server, code string) (string, []byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(server, "/")+"/v1/groups/"+url.PathEscape(code), nil)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return "", nil, fmt.Errorf("%w (is the server running? `make server`)", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return "", nil, fmt.Errorf("no group with code %s on %s", code, server)
	}
	if resp.StatusCode != http.StatusOK {
		return "", nil, fmt.Errorf("server said %s", resp.Status)
	}
	var g struct {
		ID  string `json:"id"`
		Key string `json:"key"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&g); err != nil {
		return "", nil, err
	}
	key, err := base64.StdEncoding.DecodeString(g.Key)
	if err != nil || len(key) != 32 {
		return "", nil, errors.New("server sent a bad key")
	}
	return g.ID, key, nil
}

func clamp(v, lo, hi int) int { return max(lo, min(hi, v)) }
