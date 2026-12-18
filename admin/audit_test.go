package main

import (
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// actions is the audit log as lines "<who> <module> <action> <target>: <detail>",
// oldest first, to read like a story.
func actions(events []Event) string {
	var out []string
	for i := len(events) - 1; i >= 0; i-- {
		e := events[i]
		out = append(out, fmt.Sprintf("%s %s %s %s: %s", e.UserName, e.Module, e.Action, e.Target, e.Detail))
	}
	return strings.Join(out, "\n")
}

func all() []Event { return testStore.events(EventFilter{}, 1000) }

func TestAuditLog(t *testing.T) {
	h, _ := upServer(t)
	reader.rcon(h, "mc1", "op Steve")                // refused
	inviter.rcon(h, "mc1", "whitelist add Steve")    // ran
	inviter.rcon(h, "mc1", "whitelist remove Steve") // request #1
	manager.do(h, "POST", "/requests/1/approve", nil)
	reader.do(h, "GET", "/roles", nil) // a page above their role

	got := actions(all())
	for _, want := range []string{
		"rae access new device rae-laptop: first action from this device",
		"rae minecraft refused mc1: op Steve",
		"ivy minecraft ran mc1: whitelist add Steve",
		"ivy requests requested request #1: mc1: whitelist remove Steve",
		"mo requests approved request #1: by ivy (#12): mc1: whitelist remove Steve",
		"rae access refused GET /roles: ",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("audit lacks %q; it has:\n%s", want, got)
		}
	}

	// Where each came from: the tailnet IP, and what Tailscale says it is.
	e := testStore.events(EventFilter{User: inviter.id, Module: ModMinecraft}, 1)[0]
	if e.IP != inviter.ip() || e.Device != "ivy-laptop" || e.DeviceOwner != "ivy@github" || e.PublicAddr != "203.0.113.7:41641" {
		t.Errorf("where: %+v", e.Where)
	}
	// One "new device" per person and device, not per entry.
	if n := len(testStore.events(EventFilter{User: inviter.id, Action: AuditNewDevice}, 10)); n != 1 {
		t.Errorf("%d new-device entries for ivy, want 1", n)
	}

	// Filters.
	for name, c := range map[string]struct {
		f    EventFilter
		want int
	}{
		"module":   {EventFilter{Module: ModRequests}, 2},
		"target":   {EventFilter{Target: "mc1"}, 2},
		"action":   {EventFilter{Action: AuditRefused}, 2},
		"device":   {EventFilter{Device: "mo-laptop"}, 2},
		"combined": {EventFilter{User: inviter.id, Module: ModMinecraft}, 1},
	} {
		if n := len(testStore.events(c.f, 100)); n != c.want {
			t.Errorf("filter %s: %d entries, want %d", name, n, c.want)
		}
	}

	// Admin only, it shows the entries, and looking is itself logged.
	if rec := manager.do(h, "GET", "/audit", nil); rec.Code != 403 {
		t.Errorf("manager on /audit: %d", rec.Code)
	}
	body := admin.do(h, "GET", "/audit?module=requests", nil).Body.String()
	if !strings.Contains(body, "whitelist remove Steve") || strings.Contains(body, "op Steve") {
		t.Error("the audit page does not filter by module")
	}
	if got := actions(testStore.events(EventFilter{User: admin.id, Module: ModAudit}, 1)); !strings.Contains(got, "alice audit viewed audit log: module=requests") {
		t.Errorf("viewing the log: %q", got)
	}

	// The chain checks out.
	if n, broken := testStore.verifyChain(); broken != 0 || n < 5 {
		t.Errorf("chain: %d checked, broken at %d", n, broken)
	}

	// Append-only, by privilege: the page's own role cannot change history.
	for _, q := range []string{`UPDATE audit SET detail = 'x'`, `DELETE FROM audit`, `TRUNCATE audit`, `DROP TABLE audit`} {
		if _, err := testStore.db.Exec(q); err == nil || !strings.Contains(err.Error(), "permission denied") && !strings.Contains(err.Error(), "must be owner") {
			t.Errorf("%s as the page: %v", q, err)
		}
	}
}

func TestRoleChanges(t *testing.T) {
	h, _ := upServer(t)
	testTeams.put("admin", admin)
	testTeams.put("invites", inviter)

	// The first look records what is there, as one baseline entry.
	testSrv.rolesMu.Lock()
	if err := testSrv.syncRoles(); err != nil {
		t.Fatal(err)
	}
	testSrv.rolesMu.Unlock()
	if got := actions(all()); !strings.Contains(got, "Forgejo roles baseline admin: the role teams when the page first looked") {
		t.Fatalf("no baseline:\n%s", got)
	}

	// Granted through the page: who, to whom, before and after.
	if rec := admin.do(h, "POST", "/roles/grant", url.Values{"user": {"ivy"}, "team": {"mc1-server-mgmt"}}); rec.Code != http.StatusSeeOther {
		t.Fatalf("grant: %d %q", rec.Code, rec.Body)
	}
	if got := testTeams.members("mc1-server-mgmt"); strings.Join(got, ",") != "ivy" {
		t.Fatalf("Forgejo has %v in mc1-server-mgmt", got)
	}
	e := testStore.events(EventFilter{Module: ModRoles, Action: AuditGranted}, 1)[0]
	if e.UserName != "alice" || e.Target != "ivy (#12)" || e.Detail != "mc1-server-mgmt" ||
		e.Before != "invites" || e.After != "invites, mc1-server-mgmt" || e.Device != "alice-laptop" {
		t.Errorf("grant entry: %+v", e)
	}

	// Changed in Forgejo directly: logged within a sync, by "Forgejo".
	testTeams.put("invites")
	testSrv.rolesMu.Lock()
	testSrv.syncRoles()
	testSrv.rolesMu.Unlock()
	e = testStore.events(EventFilter{Module: ModRoles, Action: AuditChanged}, 1)[0]
	if e.UserID != 0 || e.Target != "ivy (#12)" || !strings.Contains(e.Detail, "removed from invites in Forgejo") ||
		e.Before != "invites, mc1-server-mgmt" || e.After != "mc1-server-mgmt" {
		t.Errorf("outside change: %+v", e)
	}

	// Revoked through the page.
	if rec := admin.do(h, "POST", "/roles/revoke", url.Values{"team": {"mc1-server-mgmt"}, "id": {"12"}}); rec.Code != http.StatusSeeOther {
		t.Fatalf("revoke: %d %q", rec.Code, rec.Body)
	}
	if got := testTeams.members("mc1-server-mgmt"); len(got) != 0 {
		t.Errorf("still in Forgejo: %v", got)
	}
	// Not your own Admin, not without Admin, and not a team that is no role.
	for name, c := range map[string]struct {
		u    as
		form url.Values
		path string
		code int
	}{
		"own admin":  {admin, url.Values{"team": {"admin"}, "id": {"10"}}, "/roles/revoke", http.StatusForbidden},
		"not admin":  {manager, url.Values{"user": {"mo"}, "team": {"admin"}}, "/roles/grant", http.StatusForbidden},
		"not a role": {admin, url.Values{"user": {"mo"}, "team": {"Owners"}}, "/roles/grant", http.StatusBadRequest},
		"no one":     {admin, url.Values{"user": {"ghost"}, "team": {"readonly"}}, "/roles/grant", http.StatusBadRequest},
	} {
		if rec := c.u.do(h, "POST", c.path, c.form); rec.Code != c.code {
			t.Errorf("%s: %d, want %d", name, rec.Code, c.code)
		}
	}
	if n, broken := testStore.verifyChain(); broken != 0 {
		t.Errorf("chain after role changes: %d checked, broken at %d", n, broken)
	}
}

func TestCommandLimits(t *testing.T) {
	h, _ := upServer(t)
	// One at a time: a second command while one runs is refused, not queued.
	testSrv.mu.Lock()
	rec := admin.rcon(h, "mc1", "say hi")
	testSrv.mu.Unlock()
	if rec.Code != http.StatusConflict {
		t.Errorf("while busy: %d", rec.Code)
	}
	// So many a minute per person, Admins too.
	for i := 1; i < commandsPerMin; i++ {
		if rec := admin.rcon(h, "mc1", "say hi"); rec.Code != 200 {
			t.Fatalf("command %d: %d %q", i, rec.Code, rec.Body)
		}
	}
	if rec := admin.rcon(h, "mc1", "say hi"); rec.Code != http.StatusTooManyRequests {
		t.Errorf("over the limit: %d", rec.Code)
	}
	if rec := manager.rcon(h, "mc1", "say hi"); rec.Code != 200 {
		t.Errorf("someone else is not limited by it: %d", rec.Code)
	}
	if got := actions(testStore.events(EventFilter{Action: AuditRefused}, 10)); !strings.Contains(got, "another command") && !strings.Contains(got, "say hi") {
		t.Errorf("refusals not logged: %q", got)
	}
}

func TestImportsOldStateFile(t *testing.T) {
	dir := t.TempDir()
	old := `{"nextId":1,"requests":[{"id":1,"kind":"rcon","userId":12,"userName":"ivy","world":"mc1",
		"command":"whitelist remove Steve","created":"2026-12-18T12:00:00Z","status":"pending"}],
		"adds":{"12":["2026-12-18T12:00:00Z"]},"seen":{"12":{"name":"ivy","role":2,"last":"2026-12-18T12:00:00Z"}}}`
	if err := os.WriteFile(filepath.Join(dir, "state.json"), []byte(old), 0o600); err != nil {
		t.Fatal(err)
	}
	_, dsn := testDB(t)
	s, err := openStore(dsn, filepath.Join(dir, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	if r, ok := s.get(1); !ok || r.Command != "whitelist remove Steve" || r.Status != StatusPending {
		t.Errorf("request: %+v %v", r, ok)
	}
	if x := s.seenUsers()[12]; x.Name != "ivy" || x.Role != RoleInvites {
		t.Errorf("seen: %+v", x)
	}
	// The next request numbers on from the imported ones.
	if r := s.addRequest(Request{Kind: KindPasswordReset, UserID: 12, UserName: "ivy"}); r.ID != 2 {
		t.Errorf("next id: %d", r.ID)
	}
	if _, err := os.Stat(filepath.Join(dir, "state.json.imported")); err != nil {
		t.Errorf("old file not set aside: %v", err)
	}
}

func TestAuditChainCatchesTampering(t *testing.T) {
	h, _ := upServer(t)
	for _, c := range []string{"say a", "say b", "say c"} {
		manager.rcon(h, "mc1", c)
	}
	// The superuser, who can, rewrites the middle entry.
	if err := superExec(testDBName, `UPDATE audit SET detail = 'say nothing' WHERE detail = 'say b'`); err != nil {
		t.Fatal(err)
	}
	var edited int64
	testStore.db.QueryRow(`SELECT id FROM audit WHERE detail = 'say nothing'`).Scan(&edited)
	if _, broken := testStore.verifyChain(); broken != edited {
		t.Fatalf("broken at %d, want %d", broken, edited)
	}
	if body := admin.do(h, "GET", "/audit", nil).Body.String(); !strings.Contains(body, "does not match the chain") {
		t.Error("the page does not say the chain is broken")
	}
	if rec := (as{}).do(h, "GET", "/healthz", nil); rec.Code != 503 {
		t.Errorf("/healthz with a broken chain: %d", rec.Code)
	}
}

func TestAuditChainCatchesCutEnds(t *testing.T) {
	h, _ := upServer(t)
	for _, c := range []string{"say a", "say b"} {
		manager.rcon(h, "mc1", c)
	}
	var last int64
	testStore.db.QueryRow(`SELECT max(id) FROM audit`).Scan(&last)
	// The superuser deletes the newest entry: what is left still chains,
	// but the anchor outside the database remembers it.
	if err := superExec(testDBName, `DELETE FROM audit WHERE id = (SELECT max(id) FROM audit)`); err != nil {
		t.Fatal(err)
	}
	if _, broken := testStore.verifyChain(); broken != last {
		t.Fatalf("broken at %d, want the deleted %d", broken, last)
	}
	// The page carries on logging, and that does not paper over the cut.
	manager.rcon(h, "mc1", "say c")
	if _, broken := testStore.verifyChain(); broken != last {
		t.Fatalf("after a new entry: broken at %d, want the deleted %d", broken, last)
	}
}

func TestAuditChainNeedsTheKey(t *testing.T) {
	h, _ := upServer(t)
	manager.rcon(h, "mc1", "say a")
	// Recomputed with a key that is not the page's, as the superuser would
	// have to, the chain no longer checks out.
	forger := &store{chainKey: []byte("not the page's key")}
	e, err := scanEvent(testStore.db.QueryRow(`SELECT ` + eventColumns + ` FROM audit ORDER BY id DESC LIMIT 1`))
	if err != nil {
		t.Fatal(err)
	}
	var prev string
	testStore.db.QueryRow(`SELECT hash FROM audit WHERE id < $1 ORDER BY id DESC LIMIT 1`, e.ID).Scan(&prev)
	e.Detail = "say nothing"
	forged := forger.chainHash(prev, e)
	if err := superExec(testDBName, fmt.Sprintf(`UPDATE audit SET detail = 'say nothing', hash = '%s' WHERE id = %d`, forged, e.ID)); err != nil {
		t.Fatal(err)
	}
	if _, broken := testStore.verifyChain(); broken != e.ID {
		t.Fatalf("a chain forged without the key: broken at %d, want %d", broken, e.ID)
	}
}

func TestAuditAnchorFailuresAreNotFatal(t *testing.T) {
	h, _ := upServer(t)
	manager.rcon(h, "mc1", "say a")

	// An anchor left behind (a write that failed once) catches up with the
	// next entry instead of staying frozen.
	first := testStore.events(EventFilter{}, 1)[0]
	manager.rcon(h, "mc1", "say b")
	if err := testStore.writeAnchor(first.ID, first.Hash); err != nil {
		t.Fatal(err)
	}
	manager.rcon(h, "mc1", "say c")
	newest := testStore.events(EventFilter{}, 1)[0]
	if id, _, _ := testStore.readAnchor(); id != newest.ID {
		t.Fatalf("anchor at #%d, want the newest #%d", id, newest.ID)
	}
	if _, broken := testStore.verifyChain(); broken != 0 {
		t.Fatalf("broken at %d", broken)
	}

	// An unreadable anchor never costs an entry.
	if err := os.WriteFile(testStore.anchor, []byte("garbage"), 0o600); err != nil {
		t.Fatal(err)
	}
	manager.rcon(h, "mc1", "say d")
	if got := testStore.events(EventFilter{}, 1)[0].Detail; got != "say d" {
		t.Fatalf("newest entry %q, want the one made with a bad anchor", got)
	}
	if _, broken := testStore.verifyChain(); broken != -1 {
		t.Fatalf("a bad anchor should fail the check: %d", broken)
	}
}

func TestFormatOneEntriesStillCheckOut(t *testing.T) {
	upServer(t)
	// An entry as the first release wrote it: format 1, no module or where.
	old := Event{Version: 1, At: time.Date(2026, 12, 18, 13, 15, 41, 0, time.UTC), UserID: 1, UserName: "hutao",
		Action: AuditRan, World: "mc1", Detail: "whitelist list", Result: "There are 6 whitelisted players"}
	old.Hash = testStore.chainHash("", old)
	if _, err := testStore.db.Exec(`INSERT INTO audit (at, user_id, user_name, action, world, detail, result, hash)
		VALUES ($1,$2,$3,$4,$5,$6,$7,$8)`, old.At, old.UserID, old.UserName, old.Action, old.World, old.Detail, old.Result, old.Hash); err != nil {
		t.Fatal(err)
	}
	testStore.audit(Event{UserID: 1, UserName: "hutao", Module: ModMinecraft, Action: AuditRan, Target: "mc1", Detail: "list"})
	if n, broken := testStore.verifyChain(); broken != 0 || n != 2 {
		t.Fatalf("a format 1 then a format 2 entry: %d checked, broken at %d", n, broken)
	}
	// And its world counts as a target for the filter.
	if n := len(testStore.events(EventFilter{Target: "mc1"}, 10)); n != 2 {
		t.Errorf("target filter over both formats: %d", n)
	}
}
