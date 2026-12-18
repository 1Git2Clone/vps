package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"maps"
	"os"
	"slices"
	"sync"
	"time"

	_ "github.com/jackc/pgx/v5/stdlib" // registers "pgx" for database/sql
)

// Invite limits for the Invites role. The page states them in plain words
// (see invitePolicy in requests.go), so change both together.
const (
	freeAddsPerDay  = 3
	whitelistPerMin = 3
	seenWriteEvery  = 5 * time.Minute
)

// Request kinds.
const (
	KindRCON          = "rcon"
	KindPasswordReset = "password-reset"
)

// Request statuses.
const (
	StatusPending  = "pending"
	StatusApproved = "approved" // ran; Result holds the output
	StatusFailed   = "failed"   // approved, but the command failed
	StatusRejected = "rejected"
	StatusDone     = "done" // a password reset an admin carried out
)

// Request is something waiting on someone with more rights.
type Request struct {
	ID          int       `json:"id"`
	Kind        string    `json:"kind"`
	UserID      int64     `json:"userId"`   // the Forgejo user ID: the identity
	UserName    string    `json:"userName"` // their username then, if Forgejo cannot say now
	World       string    `json:"world,omitempty"`
	Command     string    `json:"command,omitempty"`
	Created     time.Time `json:"created"`
	Status      string    `json:"status"`
	DeciderID   int64     `json:"deciderId,omitempty"`
	DeciderName string    `json:"deciderName,omitempty"`
	Decided     time.Time `json:"decided,omitzero"`
	Result      string    `json:"result,omitempty"`
}

// Seen is someone who has used the page, for the Roles page.
type Seen struct {
	Name   string          `json:"name"` // their username then
	Role   Role            `json:"role"`
	Worlds map[string]Role `json:"worlds,omitempty"`
	Last   time.Time       `json:"last"`
}

// Event is one line of the audit log: who did what, when, and how it went.
type Event struct {
	ID       int64
	At       time.Time
	UserID   int64
	UserName string
	Action   string // one of the Audit* constants
	World    string
	Detail   string // the command, the request, or the role change
	Result   string // the server's answer, if any
	Hash     string // see chainHash
}

// Audit actions.
const (
	AuditRan       = "ran"
	AuditFailed    = "failed"
	AuditRefused   = "refused"
	AuditRequested = "requested"
	AuditApproved  = "approved"
	AuditRejected  = "rejected"
	AuditDone      = "done"
	AuditRole      = "role"
)

// store is the page's Postgres database (schema.sql): requests, the invite
// limits, who has been seen, and the audit log. The page's role can only add
// to the audit log, never change it; a keyed hash chain over it (chainHash)
// and an anchor file outside the database show a change made with more
// rights than that. One lock around every operation, as the page has a
// handful of users.
type store struct {
	mu     sync.Mutex
	db     *sql.DB
	minute map[int64][]time.Time // whitelist actions per user ID, in memory only
	now    func() time.Time

	// chainKey keys the audit log's hashes. It comes from the page's env
	// file, which only root can read, so the database's own superuser can
	// edit rows but cannot make the chain agree again.
	chainKey []byte
	// anchor is a file outside the database holding the newest entry's ID
	// and hash, rewritten after every entry. Without it, deleting the newest
	// entries would leave a chain that still checks out. "" in tests that
	// do not care.
	anchor string
}

// openStore connects with dsn ("" reads the standard PG* variables) and
// imports oldState, the JSON file the page kept before, if it is there.
func openStore(dsn, oldState string) (*store, error) {
	db, err := sql.Open("pgx", dsn)
	if err != nil {
		return nil, err
	}
	if err := db.Ping(); err != nil {
		db.Close()
		return nil, err
	}
	s := &store{db: db, now: time.Now, minute: map[int64][]time.Time{}}
	if oldState != "" {
		if err := s.importJSON(oldState); err != nil {
			db.Close()
			return nil, fmt.Errorf("importing %s: %w", oldState, err)
		}
	}
	return s, nil
}

// stamp is now as Postgres keeps it: to the microsecond, so a time read
// back equals the one written, which the hash chain depends on.
func (s *store) stamp() time.Time { return s.now().Truncate(time.Microsecond) }

// importJSON moves the state file the page kept before Postgres into the
// database once, then renames it so it is never read again.
func (s *store) importJSON(path string) error {
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	} else if err != nil {
		return err
	}
	var old struct {
		Requests []Request             `json:"requests"`
		Adds     map[int64][]time.Time `json:"adds"`
		Seen     map[int64]Seen        `json:"seen"`
	}
	if err := json.Unmarshal(b, &old); err != nil {
		return err
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, r := range old.Requests {
		if _, err := tx.Exec(`INSERT INTO requests (`+requestColumns+`) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12)`,
			r.ID, r.Kind, r.UserID, r.UserName, r.World, r.Command, r.Created,
			r.Status, r.DeciderID, r.DeciderName, nullTime(r.Decided), r.Result); err != nil {
			return err
		}
	}
	if len(old.Requests) > 0 {
		if _, err := tx.Exec(`SELECT setval(pg_get_serial_sequence('requests', 'id'), (SELECT max(id) FROM requests))`); err != nil {
			return err
		}
	}
	for id, ts := range old.Adds {
		for _, t := range ts {
			if _, err := tx.Exec(`INSERT INTO adds VALUES ($1, $2)`, id, t); err != nil {
				return err
			}
		}
	}
	for id, x := range old.Seen {
		if err := putSeen(tx, id, x); err != nil {
			return err
		}
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	log.Printf("store: imported %s (%d requests, %d people)", path, len(old.Requests), len(old.Seen))
	return os.Rename(path, path+".imported")
}

func nullTime(t time.Time) sql.NullTime { return sql.NullTime{Time: t, Valid: !t.IsZero()} }

// logErr logs a failed database call. The page carries on: a lost row is
// better than a page that stops answering, and the log line says what was
// lost.
func logErr(err error, what string) {
	if err != nil {
		log.Printf("store: %s: %v", what, err)
	}
}

// allowWhitelistAction counts one whitelist action against the per-minute
// limit and reports whether it fits.
func (s *store) allowWhitelistAction(user int64) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	recent := slices.DeleteFunc(slices.Clone(s.minute[user]), func(t time.Time) bool { return !t.After(now.Add(-time.Minute)) })
	if len(recent) >= whitelistPerMin {
		s.minute[user] = recent
		return false
	}
	s.minute[user] = append(recent, now)
	return true
}

// freeAddsLeft is how many whitelist adds user has left today without approval.
func (s *store) freeAddsLeft(user int64) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	var n int
	logErr(s.db.QueryRow(`SELECT count(*) FROM adds WHERE user_id = $1 AND at > $2`,
		user, s.now().Add(-24*time.Hour)).Scan(&n), "count adds")
	return freeAddsPerDay - n
}

func (s *store) recordAdd(user int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.Exec(`INSERT INTO adds VALUES ($1, $2)`, user, s.stamp())
	logErr(err, "record add")
}

func (s *store) addRequest(r Request) Request {
	s.mu.Lock()
	defer s.mu.Unlock()
	r.Created, r.Status = s.stamp(), StatusPending
	err := s.db.QueryRow(`INSERT INTO requests (kind, user_id, user_name, world, command, created, status)
		VALUES ($1,$2,$3,$4,$5,$6,$7) RETURNING id`,
		r.Kind, r.UserID, r.UserName, r.World, r.Command, r.Created, r.Status).Scan(&r.ID)
	logErr(err, "add request")
	return r
}

const requestColumns = `id, kind, user_id, user_name, world, command, created, status, decider_id, decider_name, decided, result`

func scanRequest(row interface{ Scan(...any) error }) (Request, error) {
	var r Request
	var decided sql.NullTime
	err := row.Scan(&r.ID, &r.Kind, &r.UserID, &r.UserName, &r.World, &r.Command, &r.Created,
		&r.Status, &r.DeciderID, &r.DeciderName, &decided, &r.Result)
	r.Decided = decided.Time
	return r, err
}

// requests returns those keep says to, newest first.
func (s *store) requests(keep func(Request) bool) []Request {
	s.mu.Lock()
	defer s.mu.Unlock()
	rows, err := s.db.Query(`SELECT ` + requestColumns + ` FROM requests ORDER BY id DESC`)
	if err != nil {
		logErr(err, "list requests")
		return nil
	}
	defer rows.Close()
	var out []Request
	for rows.Next() {
		r, err := scanRequest(rows)
		if err != nil {
			logErr(err, "read request")
			continue
		}
		if keep(r) {
			out = append(out, r)
		}
	}
	return out
}

func (s *store) get(id int) (Request, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	r, err := scanRequest(s.db.QueryRow(`SELECT `+requestColumns+` FROM requests WHERE id = $1`, id))
	return r, err == nil
}

// claim moves a pending request to decided by user, so two people deciding
// at once cannot both run it. It returns the request as it was.
func (s *store) claim(id int, kind string, u User, status string) (Request, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	prev, err := scanRequest(s.db.QueryRow(`SELECT `+requestColumns+` FROM requests WHERE id = $1 AND kind = $2 AND status = $3`,
		id, kind, StatusPending))
	if err != nil {
		return Request{}, false
	}
	res, err := s.db.Exec(`UPDATE requests SET status = $1, decider_id = $2, decider_name = $3, decided = $4
		WHERE id = $5 AND status = $6`, status, u.ID, u.Name, s.stamp(), id, StatusPending)
	logErr(err, "claim request")
	if err != nil {
		return Request{}, false
	}
	n, _ := res.RowsAffected()
	return prev, n == 1
}

// finish records how an approved command went.
func (s *store) finish(id int, status, result string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.Exec(`UPDATE requests SET status = $1, result = $2 WHERE id = $3`, status, result, id)
	logErr(err, "finish request")
}

type execer interface {
	Exec(string, ...any) (sql.Result, error)
}

func putSeen(db execer, id int64, x Seen) error {
	worlds, _ := json.Marshal(x.Worlds)
	_, err := db.Exec(`INSERT INTO seen VALUES ($1, $2, $3, $4, $5)
		ON CONFLICT (user_id) DO UPDATE SET name = $2, role = $3, worlds = $4, last = $5`,
		id, x.Name, x.Role, string(worlds), x.Last)
	return err
}

func scanSeen(row interface{ Scan(...any) error }) (int64, Seen, error) {
	var id int64
	var x Seen
	var worlds []byte
	err := row.Scan(&id, &x.Name, &x.Role, &worlds, &x.Last)
	if err == nil {
		json.Unmarshal(worlds, &x.Worlds)
	}
	return id, x, err
}

// seen notes that u used the page, at most once per seenWriteEvery each,
// and puts a role that changed since their last visit in the audit log.
// Forgejo keeps no history of team changes, so this is the record of them:
// when the page first saw each role, not who granted it.
func (s *store) seen(u User) {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, prev, err := scanSeen(s.db.QueryRow(`SELECT user_id, name, role, worlds, last FROM seen WHERE user_id = $1`, u.ID))
	ok := err == nil
	sameRoles := ok && prev.Role == u.Role && maps.Equal(prev.Worlds, u.Worlds)
	if sameRoles && prev.Name == u.Name && s.now().Sub(prev.Last) < seenWriteEvery {
		return
	}
	logErr(putSeen(s.db, u.ID, Seen{Name: u.Name, Role: u.Role, Worlds: u.Worlds, Last: s.stamp()}), "seen")
	if !sameRoles {
		detail := "first visit, now " + describeRoles(u.Role, u.Worlds)
		if ok {
			detail = "was " + describeRoles(prev.Role, prev.Worlds) + ", now " + describeRoles(u.Role, u.Worlds)
		}
		s.insertEvent(Event{UserID: u.ID, UserName: u.Name, Action: AuditRole, Detail: detail})
	}
}

// describeRoles is a role and its per-world additions in words:
// "Readonly; mc1: Server Management".
func describeRoles(role Role, worlds map[string]Role) string {
	out := role.String()
	for _, w := range slices.Sorted(maps.Keys(worlds)) {
		out += "; " + w + ": " + worlds[w].String()
	}
	return out
}

func (s *store) seenUsers() map[int64]Seen {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := map[int64]Seen{}
	rows, err := s.db.Query(`SELECT user_id, name, role, worlds, last FROM seen`)
	if err != nil {
		logErr(err, "list seen")
		return out
	}
	defer rows.Close()
	for rows.Next() {
		if id, x, err := scanSeen(rows); err == nil {
			out[id] = x
		}
	}
	return out
}

// audit appends e to the audit log, stamped now, and prints it for the
// service log too.
func (s *store) audit(e Event) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.insertEvent(e)
}

// chainLock is the advisory lock that makes reading the chain's head and
// adding to it one step, should two copies of the page ever run at once.
const chainLock = 0x61756469 // "audi"

// insertEvent is audit for a caller that holds mu.
func (s *store) insertEvent(e Event) {
	e.At = s.stamp()
	err := func() error {
		tx, err := s.db.Begin()
		if err != nil {
			return err
		}
		defer tx.Rollback()
		if _, err := tx.Exec(`SELECT pg_advisory_xact_lock($1)`, chainLock); err != nil {
			return err
		}
		var prev string
		err = tx.QueryRow(`SELECT hash FROM audit ORDER BY id DESC LIMIT 1`).Scan(&prev)
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		// The anchor moves only while the entry it names is still there as
		// recorded. If it is gone or changed, entries were cut off the end:
		// this entry still goes in, but the anchor stays put, so the check
		// keeps failing until someone looks; moving it would hide the cut.
		// An anchor behind the newest entry (a write that failed once) is
		// fine: verifyChain checks the keyed chain between the two.
		// Whatever happens to the anchor, the entry itself is never dropped.
		moveAnchor := false
		if anchorID, anchorHash, err := s.readAnchor(); err != nil {
			log.Printf("AUDIT LOG: cannot read the anchor (%v); not moving it", err)
		} else if anchorID == 0 {
			moveAnchor = true
		} else {
			var stored string
			err := tx.QueryRow(`SELECT hash FROM audit WHERE id = $1`, anchorID).Scan(&stored)
			moveAnchor = err == nil && stored == anchorHash
			if !moveAnchor {
				log.Printf("AUDIT LOG: anchored entry #%d is gone or changed; not moving the anchor", anchorID)
			}
		}
		e.Hash = s.chainHash(prev, e)
		if err := tx.QueryRow(`INSERT INTO audit (at, user_id, user_name, action, world, detail, result, hash)
			VALUES ($1,$2,$3,$4,$5,$6,$7,$8) RETURNING id`,
			e.At, e.UserID, e.UserName, e.Action, e.World, e.Detail, e.Result, e.Hash).Scan(&e.ID); err != nil {
			return err
		}
		if err := tx.Commit(); err != nil {
			return err
		}
		if !moveAnchor {
			return nil
		}
		return s.writeAnchor(e.ID, e.Hash)
	}()
	where := ""
	if e.World != "" {
		where = " on " + e.World
	}
	// The hash goes to the service log too: one more copy of the chain
	// outside the database.
	log.Printf("%s (#%d) %s%s: %s [%.12s]", e.UserName, e.UserID, e.Action, where, e.Detail, e.Hash)
	logErr(err, "audit")
}

// chainHash is HMAC-SHA256, keyed with chainKey, over the previous entry's
// hash and every field of e but its ID, JSON-encoded so no two different
// entries encode the same.
func (s *store) chainHash(prev string, e Event) string {
	b, _ := json.Marshal([]any{prev, e.At.UnixMicro(), e.UserID, e.UserName, e.Action, e.World, e.Detail, e.Result})
	mac := hmac.New(sha256.New, s.chainKey)
	mac.Write(b)
	return hex.EncodeToString(mac.Sum(nil))
}

// writeAnchor records the newest entry, replacing the file whole.
func (s *store) writeAnchor(id int64, hash string) error {
	if s.anchor == "" {
		return nil
	}
	tmp := s.anchor + ".tmp"
	if err := os.WriteFile(tmp, fmt.Appendf(nil, "%d %s\n", id, hash), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, s.anchor)
}

// readAnchor is the newest entry as last recorded; 0 if there is no file.
func (s *store) readAnchor() (id int64, hash string, err error) {
	if s.anchor == "" {
		return 0, "", nil
	}
	b, err := os.ReadFile(s.anchor)
	if errors.Is(err, os.ErrNotExist) {
		return 0, "", nil
	} else if err != nil {
		return 0, "", err
	}
	_, err = fmt.Sscanf(string(b), "%d %s", &id, &hash)
	return id, hash, err
}

const eventColumns = `id, at, user_id, user_name, action, world, detail, result, hash`

func scanEvent(row interface{ Scan(...any) error }) (Event, error) {
	var e Event
	err := row.Scan(&e.ID, &e.At, &e.UserID, &e.UserName, &e.Action, &e.World, &e.Detail, &e.Result, &e.Hash)
	return e, err
}

// verifyChain walks the whole audit log and returns how many entries it
// checked and the ID of the first whose hash does not follow, or of the
// anchored entry if it is gone or differs (0: intact, -1: the check itself
// failed).
// shortcut: reads every row on each call; fine for years of a handful of
// admins, keep a verified-up-to mark if it ever gets slow.
func (s *store) verifyChain() (checked int, broken int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	anchorID, anchorHash, err := s.readAnchor()
	if err != nil {
		logErr(err, "read the audit anchor")
		return 0, -1
	}
	rows, err := s.db.Query(`SELECT ` + eventColumns + ` FROM audit ORDER BY id`)
	if err != nil {
		logErr(err, "verify audit")
		return 0, -1
	}
	defer rows.Close()
	prev, anchorSeen := "", anchorID == 0
	for rows.Next() {
		e, err := scanEvent(rows)
		if err != nil {
			logErr(err, "verify audit row")
			return checked, -1
		}
		if s.chainHash(prev, e) != e.Hash {
			return checked, e.ID
		}
		if e.ID == anchorID {
			if e.Hash != anchorHash {
				return checked, e.ID
			}
			anchorSeen = true
		}
		prev = e.Hash
		checked++
	}
	if rows.Err() != nil {
		logErr(rows.Err(), "verify audit")
		return checked, -1
	}
	if !anchorSeen { // the newest entry, and maybe more, were deleted
		return checked, anchorID
	}
	return checked, 0
}

// events is up to limit audit entries, newest first, older than before
// (0: from the newest) and by user (0: anyone).
func (s *store) events(before, user int64, limit int) []Event {
	s.mu.Lock()
	defer s.mu.Unlock()
	if before <= 0 {
		before = 1 << 62
	}
	rows, err := s.db.Query(`SELECT `+eventColumns+` FROM audit
		WHERE id < $1 AND ($2 = 0 OR user_id = $2) ORDER BY id DESC LIMIT $3`, before, user, limit)
	if err != nil {
		logErr(err, "read audit")
		return nil
	}
	defer rows.Close()
	var out []Event
	for rows.Next() {
		if e, err := scanEvent(rows); err == nil {
			out = append(out, e)
		} else {
			logErr(err, "read audit row")
		}
	}
	return out
}
