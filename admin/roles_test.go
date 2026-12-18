package main

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestClassify(t *testing.T) {
	for cmd, want := range map[string]Role{
		"help":                         RoleReadonly,
		"help whitelist":               RoleReadonly,
		"list":                         RoleReadonly,
		"whitelist list":               RoleReadonly,
		"banlist":                      RoleReadonly,
		"whitelist add Steve":          RoleInvites,
		"whitelist remove Steve":       RoleInvites,
		"whitelist add a;op b":         RoleServer, // not a player name: whitelist, unlimited
		"whitelist add":                RoleServer,
		"whitelist off":                RoleServer,
		"say hi":                       RoleServer,
		"minecraft:kick Steve":         RoleServer,
		"chunky start":                 RoleServer,
		"somemod reload":               RoleAdmin, // not listed: deny by default
		"setblock 0 0 0 command_block": RoleAdmin,
		"function foo:bar":             RoleAdmin,
		`tellraw @a {"text":"hi"}`:     RoleServer,
		`tellraw @a {"text":"x","click\u005fevent":{"action":"run\u005fcommand","command":"op mo"}}`: RoleAdmin,
		`tellraw @a {text:"x","click\x5fevent":{action:"run\x5fcommand",command:"op mo"}}`:           RoleAdmin,
		`tellraw @a {"nbt":"msg","storage":"x:y","interpret":true}`:                                  RoleAdmin,
		`say back\slash`: RoleAdmin,
		`tellraw @a {"text":"free diamonds","click_event":{"action":"run_command","command":"op mo"}}`:                                            RoleAdmin,
		`tellraw @a {"text":"x","clickEvent":{"action":"run_command","value":"/op mo"}}`:                                                          RoleAdmin,
		`give @p written_book[written_book_content={title:"a",author:"b",pages:[{text:"x",click_event:{action:"run_command",command:"op mo"}}]}]`: RoleAdmin,
		"":                     RoleAdmin,
		"op Steve":             RoleAdmin,
		"minecraft:op Steve":   RoleAdmin,
		"OP Steve":             RoleAdmin,
		"/op Steve":            RoleAdmin, // "//op" in the box, one "/" trimmed
		"//op Steve":           RoleAdmin,
		"somemod:op Steve":     RoleAdmin,
		"/minecraft:stop":      RoleAdmin,
		"execute run op Steve": RoleAdmin,
		"stop":                 RoleAdmin,
		"list uuids":           RoleReadonly,
	} {
		if got, _, _ := classify(cmd); got != want {
			t.Errorf("classify(%q) = %s, want %s", cmd, got, want)
		}
	}
}

func TestRoleFromGroups(t *testing.T) {
	for _, c := range []struct {
		groups string
		role   Role
		worlds map[string]Role
	}{
		{"", RoleNone, nil},
		{"admin", RoleNone, nil},
		{"admin:readonly", RoleReadonly, nil},
		{"admin:invites,admin:readonly", RoleInvites, nil},
		{"admin:server-mgmt", RoleServer, nil},
		{"admin:admin", RoleAdmin, nil},
		{"other:admin", RoleNone, nil}, // another org's team
		{"admin:Owners", RoleNone, nil},
		{"admin:mc1-server-mgmt", RoleNone, map[string]Role{"mc1": RoleServer}},
		{"admin:readonly,admin:mc2-invites", RoleReadonly, map[string]Role{"mc2": RoleInvites}},
		{"admin:server-mgmt,admin:mc1-invites", RoleServer, nil}, // lower than org-wide: nothing added
		{"admin:mc1-admin", RoleNone, nil},                       // admin is never per world
		{"admin:mc9-server-mgmt", RoleNone, nil},                 // no such world
		{"other:mc1-server-mgmt", RoleNone, nil},
	} {
		role, worlds := roleFrom(strings.Split(c.groups, ","), "admin", []string{"mc1", "mc2"})
		if role != c.role || len(worlds) != len(c.worlds) {
			t.Errorf("roleFrom(%q) = %s %v, want %s %v", c.groups, role, worlds, c.role, c.worlds)
			continue
		}
		for w, r := range c.worlds {
			if worlds[w] != r {
				t.Errorf("roleFrom(%q)[%s] = %s, want %s", c.groups, w, worlds[w], r)
			}
		}
	}
}

// A role on one world reaches that world only.
func TestPerWorldRoles(t *testing.T) {
	h, _ := upServer(t)
	mc1only := as{15, "sam", "admin,admin:mc1-server-mgmt"}
	mixed := as{16, "kit", "admin,admin:readonly,admin:mc1-server-mgmt"}

	// Worlds with no role are hidden and refused.
	body := mc1only.do(h, "GET", "/minecraft/rcon", nil).Body.String()
	if !strings.Contains(body, `value="mc1"`) || strings.Contains(body, `value="mc2"`) {
		t.Error("the picker should offer mc1 and not mc2")
	}
	if body := mc1only.do(h, "GET", "/minecraft", nil).Body.String(); strings.Contains(body, "mc2.example") {
		t.Error("the Minecraft page shows mc2")
	}
	if rec := mc1only.rcon(h, "mc2", "list"); rec.Code != http.StatusBadRequest {
		t.Errorf("mc1-only on mc2: %d", rec.Code)
	}
	if rec := mc1only.rcon(h, "mc1", "say hi"); rec.Code != 200 {
		t.Errorf("mc1-only on mc1: %d %q", rec.Code, rec.Body)
	}

	// Readonly everywhere, Server Management on mc1.
	if rec := mixed.rcon(h, "mc1", "kick Steve"); rec.Code != 200 {
		t.Errorf("mixed, kick on mc1: %d", rec.Code)
	}
	if rec := mixed.rcon(h, "mc2", "kick Steve"); rec.Code != http.StatusForbidden || !strings.Contains(rec.Body.String(), "on mc2 you have Readonly") {
		t.Errorf("mixed, kick on mc2: %d %q", rec.Code, rec.Body)
	}

	// Approvals follow the world too.
	inviter.rcon(h, "mc2", "whitelist remove Steve") // #1
	inviter.rcon(h, "mc1", "whitelist remove Alex")  // #2
	body = mixed.do(h, "GET", "/requests", nil).Body.String()
	if strings.Contains(body, "remove Steve") || !strings.Contains(body, "remove Alex") {
		t.Error("mixed should see mc1's request only")
	}
	if rec := mixed.do(h, "POST", "/requests/1/approve", nil); rec.Code != http.StatusForbidden {
		t.Errorf("mixed approving mc2's request: %d", rec.Code)
	}
	if rec := mixed.do(h, "POST", "/requests/2/approve", nil); rec.Code != http.StatusSeeOther {
		t.Errorf("mixed approving mc1's request: %d", rec.Code)
	}

	// The profile groups worlds by role.
	body = mixed.do(h, "GET", "/profile", nil).Body.String()
	if !strings.Contains(body, "on mc1</span>") || !strings.Contains(body, "on mc2</span>") {
		t.Error("profile should list mc1 and mc2 under their roles")
	}
}

func upServer(t *testing.T) (http.Handler, *[]string) {
	var up atomic.Bool
	up.Store(true)
	h, scaled, _ := testServer(t, &up, echo)
	return h, scaled
}

func TestIdentity(t *testing.T) {
	h, _ := upServer(t)

	// Not through caddy: refused even with good headers.
	req := httptest.NewRequest("GET", "/", nil)
	req.RemoteAddr = "172.18.0.9:5555"
	req.Header.Set("X-Auth-Request-Preferred-Username", "alice")
	req.Header.Set("X-Auth-Request-Groups", "admin:admin")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Errorf("from another container: %d, want 403", rec.Code)
	}

	if rec := (as{}).do(h, "GET", "/", nil); rec.Code != http.StatusUnauthorized {
		t.Errorf("no user: %d, want 401", rec.Code)
	}
	for _, id := range []string{"", "0", "-1", "alice", "1.5"} {
		rec := admin.do(h, "GET", "/", nil, "X-Auth-Request-User", id)
		if rec.Code != http.StatusUnauthorized {
			t.Errorf("user ID %q: %d, want 401", id, rec.Code)
		}
	}
	// The seeded admin is matched by ID, so a rename keeps Admin and taking
	// their old username gets nothing.
	if rec := (as{99, "root-renamed", "admin"}).do(h, "GET", "/roles", nil); rec.Code != 200 {
		t.Errorf("seeded admin, renamed: %d", rec.Code)
	}
	if rec := (as{50, "root", "admin"}).do(h, "GET", "/", nil); rec.Code != http.StatusForbidden {
		t.Errorf("someone else named root: %d", rec.Code)
	}
	if rec := nobody.do(h, "GET", "/", nil); rec.Code != http.StatusForbidden || !strings.Contains(rec.Body.String(), "not in any of the roles") {
		t.Errorf("no role: %d", rec.Code)
	}
	if rec := nobody.do(h, "GET", "/profile", nil); rec.Code != 200 {
		t.Errorf("no role, profile: %d", rec.Code)
	}
	if rec := seeded.do(h, "GET", "/roles", nil); rec.Code != 200 {
		t.Errorf("seeded admin, roles: %d", rec.Code)
	}
	if rec := get(h, "/healthz"); rec.Code != 200 {
		t.Errorf("healthz: %d", rec.Code)
	}
}

func TestPagesByRole(t *testing.T) {
	h, _ := upServer(t)
	for _, c := range []struct {
		u    as
		path string
		code int
	}{
		{reader, "/minecraft/rcon", 200},
		{reader, "/requests", 403},
		{inviter, "/requests", 403},
		{manager, "/requests", 200},
		{manager, "/roles", 403},
		{admin, "/roles", 200},
	} {
		if rec := c.u.do(h, "GET", c.path, nil); rec.Code != c.code {
			t.Errorf("%s %s: %d, want %d", c.u.name, c.path, rec.Code, c.code)
		}
	}
	// The nav only offers what the role can open.
	body := reader.do(h, "GET", "/", nil).Body.String()
	if strings.Contains(body, `href="/requests"`) || strings.Contains(body, `href="/roles"`) {
		t.Error("readonly nav shows Requests or Roles")
	}
	if body := admin.do(h, "GET", "/", nil).Body.String(); !strings.Contains(body, `href="/roles"`) || !strings.Contains(body, "popovertarget") {
		t.Error("admin page lacks the Roles link or the profile menu")
	}
}

// The "what you can run" panel shows a role its own groups and no more.
func TestCommandPanel(t *testing.T) {
	h, _ := upServer(t)
	for _, c := range []struct {
		u        as
		path     string
		has, not []string
	}{
		{reader, "/minecraft/rcon", []string{"<code>banlist</code>"}, []string{"<code>kick</code>", "Invites"}},
		{inviter, "/profile", []string{"<code>whitelist add &lt;player&gt;</code>", "3 of 3 adds left today"}, []string{"<code>kick</code>"}},
		{manager, "/minecraft/rcon", []string{"<code>kick</code>", "<code>chunky</code>"}, []string{"Everything else", "a day to a whitelist yourself"}},
		{admin, "/profile", []string{"Everything else", "<code>op</code>"}, nil},
	} {
		body := c.u.do(h, "GET", c.path, nil).Body.String()
		for _, s := range c.has {
			if !strings.Contains(body, s) {
				t.Errorf("%s %s lacks %q", c.u.name, c.path, s)
			}
		}
		for _, s := range c.not {
			if strings.Contains(body, s) {
				t.Errorf("%s %s shows %q", c.u.name, c.path, s)
			}
		}
	}
}

func TestCommandsByRole(t *testing.T) {
	h, _ := upServer(t)
	for _, c := range []struct {
		u    as
		cmd  string
		code int
	}{
		{reader, "list", 200},
		{reader, "help", 200},
		{reader, "say hi", 403},
		{reader, "whitelist add Steve", 403},
		{manager, "say hi", 200},
		{manager, "op Steve", 403},
		{admin, "op Steve", 200},
	} {
		if rec := c.u.rcon(h, "mc1", c.cmd); rec.Code != c.code {
			t.Errorf("%s %q: %d %q, want %d", c.u.name, c.cmd, rec.Code, rec.Body, c.code)
		}
	}
}

func TestInviteLimits(t *testing.T) {
	h, _ := upServer(t)
	clock := time.Date(2026, 12, 18, 12, 0, 0, 0, time.UTC)
	testStore.now = func() time.Time { return clock }

	// Three adds run straight away, counting down.
	for i, left := range []string{"2 of 3", "1 of 3", "0 of 3"} {
		rec := inviter.rcon(h, "mc1", "whitelist add Player"+string(rune('A'+i)))
		if rec.Code != 200 || !strings.Contains(rec.Body.String(), left+" adds left today") {
			t.Fatalf("add %d: %d %q", i, rec.Code, rec.Body)
		}
	}
	// A fourth in the same minute hits the per-minute limit.
	if rec := inviter.rcon(h, "mc1", "whitelist add PlayerD"); rec.Code != http.StatusTooManyRequests {
		t.Fatalf("4th in a minute: %d", rec.Code)
	}
	// A minute on, it becomes a request instead of running.
	clock = clock.Add(time.Minute)
	rec := inviter.rcon(h, "mc1", "whitelist add PlayerD")
	if rec.Code != http.StatusAccepted || !strings.Contains(rec.Body.String(), "request #1") {
		t.Fatalf("over the daily allowance: %d %q", rec.Code, rec.Body)
	}
	// A removal always waits.
	if rec := inviter.rcon(h, "mc1", "whitelist remove PlayerA"); rec.Code != http.StatusAccepted {
		t.Fatalf("remove: %d %q", rec.Code, rec.Body)
	}
	// A day later the allowance is back.
	clock = clock.Add(24 * time.Hour)
	if rec := inviter.rcon(h, "mc1", "whitelist add PlayerE"); rec.Code != 200 {
		t.Fatalf("next day: %d %q", rec.Code, rec.Body)
	}
	// Server Management has no limits.
	for i := 0; i < 5; i++ {
		if rec := manager.rcon(h, "mc1", "whitelist remove PlayerA"); rec.Code != 200 {
			t.Fatalf("manager remove %d: %d", i, rec.Code)
		}
	}
}

func TestApprovals(t *testing.T) {
	h, _ := upServer(t)
	inviter.rcon(h, "mc1", "whitelist remove Steve")      // request #1
	inviter.do(h, "POST", "/profile/password-reset", nil) // request #2
	inviter.do(h, "POST", "/profile/password-reset", nil) // still only one pending

	if rec := inviter.do(h, "POST", "/requests/1/approve", nil); rec.Code != http.StatusForbidden {
		t.Errorf("inviter approving: %d", rec.Code)
	}
	if rec := manager.do(h, "POST", "/requests/2/done", nil); rec.Code != http.StatusForbidden {
		t.Errorf("manager closing a password reset: %d", rec.Code)
	}
	if rec := manager.do(h, "POST", "/requests/1/done", nil); rec.Code != http.StatusForbidden {
		t.Errorf("done on a whitelist request: %d", rec.Code)
	}
	body := manager.do(h, "GET", "/requests", nil).Body.String()
	if !strings.Contains(body, "/whitelist remove Steve") || strings.Contains(body, "Password reset") {
		t.Error("manager should see the whitelist request and not the reset")
	}

	if rec := manager.do(h, "POST", "/requests/1/approve", nil); rec.Code != http.StatusSeeOther {
		t.Fatalf("approve: %d %q", rec.Code, rec.Body)
	}
	r, _ := testStore.get(1)
	if r.Status != StatusApproved || r.DeciderID != 11 || !strings.Contains(r.Result, "ran whitelist remove Steve") {
		t.Fatalf("after approve: %+v", r)
	}
	if rec := admin.do(h, "POST", "/requests/1/reject", nil); rec.Code != http.StatusConflict {
		t.Errorf("deciding twice: %d", rec.Code)
	}
	if rec := admin.do(h, "POST", "/requests/2/done", nil); rec.Code != http.StatusSeeOther {
		t.Errorf("admin closing the reset: %d", rec.Code)
	}
	if len(testStore.requests(func(Request) bool { return true })) != 2 {
		t.Error("a second pending reset was filed")
	}
	// The inviter sees how both went.
	body = inviter.do(h, "GET", "/profile", nil).Body.String()
	for _, want := range []string{"status-approved", "status-done", "3 of 3 adds left today", "/user/settings/account"} {
		if !strings.Contains(body, want) {
			t.Errorf("profile lacks %q", want)
		}
	}
}

func TestStorePersists(t *testing.T) {
	h, _ := upServer(t)
	inviter.rcon(h, "mc1", "whitelist remove Steve")
	again, err := openStore(testStore.path)
	if err != nil {
		t.Fatal(err)
	}
	if r, ok := again.get(1); !ok || r.Command != "whitelist remove Steve" {
		t.Fatalf("reopened: %+v %v", r, ok)
	}
}
