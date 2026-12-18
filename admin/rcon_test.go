package main

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// fakeWorld is a Minecraft RCON server that knows one password and answers
// every command with reply(command). While up is false it hangs up at once,
// as a world that is still booting would.
func fakeWorld(t *testing.T, password string, up *atomic.Bool, reply func(string) string) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			if !up.Load() {
				conn.Close()
				continue
			}
			go serveFake(conn, password, reply)
		}
	}()
	return ln.Addr().String()
}

func serveFake(conn net.Conn, password string, reply func(string) string) {
	defer conn.Close()
	buf := make([]byte, 1460)
	for {
		// Let whatever the client sends back to back pile up, as it can over
		// a real network, then read the way Minecraft's RconClient does: one
		// read is one packet, and anything else hangs up.
		time.Sleep(5 * time.Millisecond)
		n, err := conn.Read(buf)
		if err != nil || n < 14 || int(binary.LittleEndian.Uint32(buf)) != n-4 {
			return
		}
		id := int32(binary.LittleEndian.Uint32(buf[4:]))
		typ := int32(binary.LittleEndian.Uint32(buf[8:]))
		body := buf[12:n]
		text := strings.TrimRight(string(body), "\x00")
		switch typ {
		case typeAuth:
			if text != password {
				id = -1
			}
			writeFake(conn, id, typeCommand, "")
		case typeCommand:
			// As Minecraft does: a long reply goes out in 4096-byte packets.
			r := reply(text)
			for len(r) > 4096 {
				writeFake(conn, id, typeResponse, r[:4096])
				r = r[4096:]
			}
			writeFake(conn, id, typeResponse, r)
		default:
			writeFake(conn, id, typeResponse, fmt.Sprintf("Unknown request %x", typ))
		}
	}
}

func writeFake(conn net.Conn, id, typ int32, body string) {
	binary.Write(conn, binary.LittleEndian, int32(10+len(body)))
	binary.Write(conn, binary.LittleEndian, id)
	binary.Write(conn, binary.LittleEndian, typ)
	conn.Write(append([]byte(body), 0, 0))
}

func TestRCON(t *testing.T) {
	var up atomic.Bool
	up.Store(true)
	addr := fakeWorld(t, "pw", &up, func(c string) string { return "ran " + c })

	c, err := dialRCON(addr, "pw", time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	for _, cmd := range []string{"list", "say hi"} {
		got, err := c.Run(cmd)
		if err != nil || got != "ran "+cmd {
			t.Fatalf("Run(%q) = %q, %v", cmd, got, err)
		}
	}

	// A reply longer than one packet comes back whole, formatting removed.
	long := strings.Repeat("§6/command§r <args>\n", 800)
	addr2 := fakeWorld(t, "pw", &up, func(string) string { return long })
	c2, err := dialRCON(addr2, "pw", time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer c2.Close()
	got, err := c2.Run("help")
	if want := strings.Repeat("/command <args>\n", 800); err != nil || got != want {
		t.Fatalf("long reply: %d bytes, want %d, err %v", len(got), len(want), err)
	}

	if _, err := dialRCON(addr, "wrong", time.Second); err != ErrAuth {
		t.Fatalf("wrong password: got %v, want ErrAuth", err)
	}
}

// testServer is a server with one world, "mc1", on a fake RCON whose replies
// come from reply. The fake scaler records what it was sent and brings the
// world up or down to match.
func testServer(t *testing.T, up *atomic.Bool, reply func(string) string) (http.Handler, *[]string, string) {
	t.Helper()
	addr := fakeWorld(t, "pw", up, reply)
	host, port, _ := net.SplitHostPort(addr)
	var scaled []string
	scaler := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		scaledMu.Lock()
		scaled = append(scaled, string(b))
		scaledMu.Unlock()
		up.Store(strings.Contains(string(b), `"action":"up"`))
	}))
	t.Cleanup(scaler.Close)
	trigger := filepath.Join(t.TempDir(), "trigger")
	s := &server{
		worlds: []World{
			{Name: "mc1", Container: host, Hosts: []string{"mc.example"}, Minecraft: "26.1.2", password: "pw"},
			// The same fake server under another name, for per-world roles.
			{Name: "mc2", Container: host, Hosts: []string{"mc2.example"}, Minecraft: "26.1.2", password: "pw"},
		},
		scalerURL: scaler.URL,
		trigger:   trigger,
		rconPort:  port,
		pages:     mustLoadPages(),

		org:          "admin",
		admins:       []int64{99}, // root
		trustedProxy: "192.0.2.1", // httptest's RemoteAddr: "caddy"
		forgejoURL:   "https://git.example",
	}
	var err error
	testDBName, testDSN = testDB(t)
	if s.store, err = openStore(testDSN, ""); err != nil {
		t.Fatal(err)
	}
	s.store.chainKey = []byte("test key, 32 bytes or more, ok..")
	s.store.anchor = filepath.Join(t.TempDir(), "audit-anchor")
	testStore = s.store
	var forgejoURL string
	testTeams, forgejoURL = newFakeTeams(t)
	s.forgejo = newForgejo(forgejoURL, "tok", s.org)
	// Each test user's tailnet IP (see as.do) is a device of theirs.
	var devices []tailnetDevice
	for _, u := range []as{admin, manager, inviter, reader, nobody, seeded} {
		devices = append(devices, tailnetDevice{IPs: []string{u.ip()}, Name: u.name + "-laptop", Owner: u.name + "@github", Addr: "203.0.113.7:41641"})
	}
	snapshot, _ := json.Marshal(devices)
	s.tailnet = &tailnet{path: filepath.Join(t.TempDir(), "tailnet.json")}
	if err := os.WriteFile(s.tailnet.path, snapshot, 0o600); err != nil {
		t.Fatal(err)
	}
	testSrv = s
	t.Cleanup(func() { s.store.db.Close() })
	directory = nil // usernames only, unless a test sets a fake Forgejo
	wakeEvery = time.Millisecond
	sleepAfter = 50 * time.Millisecond
	return s.routes(), &scaled, trigger
}

// testStore is the last testServer's store, for tests that look inside,
// testDBName and testDSN its database, testSrv the server itself and
// testTeams its fake Forgejo teams.
var (
	testStore           *store
	testDBName, testDSN string
	testSrv             *server
	testTeams           *fakeTeams
)

// as is a user as caddy would present them: a name and Forgejo groups.
type as struct {
	id           int64
	name, groups string
}

var (
	admin   = as{10, "alice", "admin,admin:admin"}
	manager = as{11, "mo", "admin,admin:server-mgmt"}
	inviter = as{12, "ivy", "admin,admin:invites"}
	reader  = as{13, "rae", "admin,admin:readonly"}
	nobody  = as{14, "ned", "admin"}
	seeded  = as{99, "root", "admin"} // in ADMINS, in no team
)

// ip is u's tailnet IP, as caddy would report it.
func (u as) ip() string { return fmt.Sprintf("100.100.0.%d", u.id) }

func (u as) do(h http.Handler, method, path string, form url.Values, header ...string) *httptest.ResponseRecorder {
	var body *strings.Reader
	if form != nil {
		body = strings.NewReader(form.Encode())
	} else {
		body = strings.NewReader("")
	}
	req := httptest.NewRequest(method, path, body)
	if form != nil {
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	}
	if u.name != "" {
		req.Header.Set("X-Forwarded-For", u.ip())
		req.Header.Set("X-Auth-Request-User", strconv.FormatInt(u.id, 10))
		req.Header.Set("X-Auth-Request-Preferred-Username", u.name)
		req.Header.Set("X-Auth-Request-Groups", u.groups)
	}
	for i := 0; i+1 < len(header); i += 2 {
		req.Header.Set(header[i], header[i+1])
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func (u as) rcon(h http.Handler, world, command string, header ...string) *httptest.ResponseRecorder {
	return u.do(h, "POST", "/minecraft/rcon", url.Values{"world": {world}, "command": {command}}, header...)
}

// post runs a command as an Admin.
func post(h http.Handler, world, command string, header ...string) *httptest.ResponseRecorder {
	return admin.rcon(h, world, command, header...)
}

func echo(c string) string {
	if c == "list" {
		return "There are 0 of a max of 20 players online: "
	}
	return "ran " + c
}

// scaledMu guards the fake scaler's record, which its handler and the
// sleep countdowns write from their own goroutines.
var scaledMu sync.Mutex

func scalerCalls(scaled *[]string) string {
	scaledMu.Lock()
	defer scaledMu.Unlock()
	return strings.Join(*scaled, " ")
}

func TestSleepingWorldIsWokenAndPutBack(t *testing.T) {
	var up atomic.Bool
	h, scaled, _ := testServer(t, &up, echo)
	upCall := `{"action":"up","backend":"127.0.0.1:25565"}`
	downCall := `{"action":"down","backend":"127.0.0.1:25565"}`

	// Two commands in a row wake it once, and it stays up between them.
	for _, c := range []string{"/say hi", "/say again"} {
		rec := post(h, "mc1", c)
		if rec.Code != 200 || !strings.Contains(rec.Body.String(), "ran "+strings.TrimPrefix(c, "/")) {
			t.Fatalf("%s: got %d %q", c, rec.Code, rec.Body)
		}
	}
	if got := scalerCalls(scaled); got != upCall {
		t.Fatalf("after two commands the scaler got %q, want one wake", got)
	}
	// sleepAfter on from the last command, it goes back to sleep.
	deadline := time.Now().Add(2 * time.Second)
	for scalerCalls(scaled) != upCall+" "+downCall {
		if time.Now().After(deadline) {
			t.Fatalf("scaler got %q, want a wake then a sleep", scalerCalls(scaled))
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestAwakeWorldIsLeftAlone(t *testing.T) {
	var up atomic.Bool
	up.Store(true)
	h, scaled, trigger := testServer(t, &up, echo)

	if rec := post(h, "mc1", "list"); rec.Code != 200 {
		t.Fatalf("got %d %q", rec.Code, rec.Body)
	}
	if len(*scaled) != 0 {
		t.Fatalf("scaler called for an awake world: %v", *scaled)
	}
	if _, err := os.Stat(trigger); err == nil {
		t.Fatal("list should not reload the allowlist")
	}
}

func TestWhitelistChangeReloadsWhenNobodyIsOn(t *testing.T) {
	var up atomic.Bool
	up.Store(true)
	h, _, trigger := testServer(t, &up, echo)

	rec := post(h, "mc1", "whitelist add bob")
	if rec.Code != 200 || !strings.Contains(rec.Body.String(), "mc-router is restarting") {
		t.Fatalf("got %d %q", rec.Code, rec.Body)
	}
	if _, err := os.Stat(trigger); err != nil {
		t.Fatalf("trigger not written: %v", err)
	}
}

func TestWhitelistChangeWaitsWhileSomeoneIsOn(t *testing.T) {
	var up atomic.Bool
	up.Store(true)
	h, _, trigger := testServer(t, &up, func(c string) string {
		if c == "list" {
			return "There are 1 of a max of 20 players online: alice"
		}
		return "ok"
	})

	rec := post(h, "mc1", "whitelist remove bob")
	if rec.Code != 200 || !strings.Contains(rec.Body.String(), "not restarted") {
		t.Fatalf("got %d %q", rec.Code, rec.Body)
	}
	if _, err := os.Stat(trigger); err == nil {
		t.Fatal("trigger written while someone was on")
	}
}

func TestRefused(t *testing.T) {
	var up atomic.Bool
	up.Store(true)
	h, _, _ := testServer(t, &up, echo)

	for name, rec := range map[string]*httptest.ResponseRecorder{
		"unknown world": post(h, "mc9", "list"),
		"no command":    post(h, "mc1", " / "),
		"two commands":  post(h, "mc1", "list\nop bob"),
		"cross-site":    post(h, "mc1", "op bob", "Sec-Fetch-Site", "cross-site"),
		"other origin":  post(h, "mc1", "op bob", "Origin", "https://pages.example"),
	} {
		if rec.Code < 400 || rec.Code >= 500 {
			t.Errorf("%s: got %d, want a 4xx", name, rec.Code)
		}
	}
}

func get(h http.Handler, path string) *httptest.ResponseRecorder {
	return admin.do(h, "GET", path, nil)
}

func TestPages(t *testing.T) {
	var up atomic.Bool
	up.Store(true)
	h, _, _ := testServer(t, &up, func(c string) string {
		return "There are 1 of a max of 20 players online: alice"
	})

	for path, want := range map[string][]string{
		"/":                          {"<title>Overview · Admin</title>", "2 of 2 worlds up", `href="/" aria-current="page"`},
		"/minecraft":                 {"<title>Minecraft · Admin</title>", "mc.example", "Minecraft 26.1.2", "1 / 20 · alice", "badge-up", `href="/minecraft/rcon?world=mc1"`, `href="/minecraft" aria-current="page"`},
		"/minecraft/rcon":            {"<title>RCON · Admin</title>", `id="rcon-form"`, ">mc.example</option>", `href="/minecraft/rcon" aria-current="page"`},
		"/minecraft/rcon?world=mc1":  {`<option value="mc1" selected>`},
		"/minecraft/rcon?world=evil": {`<option value="mc1" selected>`}, // unknown: the first
	} {
		rec := get(h, path)
		body := rec.Body.String()
		if rec.Code != 200 {
			t.Fatalf("%s: %d %s", path, rec.Code, body)
		}
		for _, w := range want {
			if !strings.Contains(body, w) {
				t.Errorf("%s: missing %q", path, w)
			}
		}
	}
	if rec := get(h, "/nope"); rec.Code != 404 {
		t.Errorf("/nope: %d", rec.Code)
	}
}

func TestAsleepWorldCard(t *testing.T) {
	var up atomic.Bool
	h, _, _ := testServer(t, &up, echo)
	body := get(h, "/minecraft").Body.String()
	for _, w := range []string{"badge-down", "asleep, wakes on join"} {
		if !strings.Contains(body, w) {
			t.Errorf("missing %q", w)
		}
	}
}
