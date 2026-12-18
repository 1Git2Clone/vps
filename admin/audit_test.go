package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func actions(events []Event) string {
	var out []string
	for i := len(events) - 1; i >= 0; i-- { // oldest first, to read like a story
		e := events[i]
		out = append(out, e.UserName+" "+e.Action+" "+e.Detail)
	}
	return strings.Join(out, "\n")
}

func TestAuditLog(t *testing.T) {
	h, _ := upServer(t)
	reader.rcon(h, "mc1", "op Steve")                // refused
	inviter.rcon(h, "mc1", "whitelist add Steve")    // ran
	inviter.rcon(h, "mc1", "whitelist remove Steve") // request #1
	manager.do(h, "POST", "/requests/1/approve", nil)

	got := actions(testStore.events(0, 0, 100))
	for _, want := range []string{
		"rae role first visit, now Readonly",
		"rae refused op Steve",
		"ivy ran whitelist add Steve",
		"ivy requested request #1: whitelist remove Steve",
		"mo approved request #1 by ivy (#12): whitelist remove Steve",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("audit lacks %q; it has:\n%s", want, got)
		}
	}
	if e := testStore.events(0, 12, 100); len(e) == 0 || e[0].UserID != 12 {
		t.Errorf("filter by user: %+v", e)
	}

	// A role change is recorded at the next visit.
	promoted := inviter
	promoted.groups = "admin,admin:server-mgmt"
	promoted.do(h, "GET", "/profile", nil)
	if got := actions(testStore.events(0, 12, 1)); !strings.Contains(got, "was Invites, now Server Management") {
		t.Errorf("role change: %q", got)
	}

	// Admin only, and it shows the entries.
	if rec := manager.do(h, "GET", "/audit", nil); rec.Code != 403 {
		t.Errorf("manager on /audit: %d", rec.Code)
	}
	if body := admin.do(h, "GET", "/audit", nil).Body.String(); !strings.Contains(body, "whitelist remove Steve") {
		t.Error("audit page lacks the request")
	}

	// The chain checks out, and shows on the page.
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
	var e Event
	row := testStore.db.QueryRow(`SELECT ` + eventColumns + ` FROM audit ORDER BY id DESC LIMIT 1`)
	if err := row.Scan(&e.ID, &e.At, &e.UserID, &e.UserName, &e.Action, &e.World, &e.Detail, &e.Result, &e.Hash); err != nil {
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
	first := testStore.events(0, 0, 1)[0]
	manager.rcon(h, "mc1", "say b")
	if err := testStore.writeAnchor(first.ID, first.Hash); err != nil {
		t.Fatal(err)
	}
	manager.rcon(h, "mc1", "say c")
	newest := testStore.events(0, 0, 1)[0]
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
	if got := testStore.events(0, 0, 1)[0].Detail; got != "say d" {
		t.Fatalf("newest entry %q, want the one made with a bad anchor", got)
	}
	if _, broken := testStore.verifyChain(); broken != -1 {
		t.Fatalf("a bad anchor should fail the check: %d", broken)
	}
}
