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
	commandsPerMin  = 20 // per person, any role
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

// Event is one line of the audit log: who did what to what, from where,
// when, and how it went.
type Event struct {
	ID       int64
	Version  int // the entry's format; see chainHash
	At       time.Time
	UserID   int64  // 0: the page itself, e.g. noticing a change made in Forgejo
	UserName string // their username then
	Module   string // the part of the page: minecraft, requests, roles, access, audit
	Action   string // one of the Audit* constants
	Target   string // what it acted on: a world, "request #3", a person
	World    string // format 1 only; format 2 puts the world in Target
	Detail   string // the command, the request, the team
	Result   string // the server's answer, if any
	Before   string // for a change: the value before
	After    string // and after
	Where
	Hash string
}

// Where is where a request came from. The page is tailnet-only, so the
// address is a tailnet IP; Tailscale says which device that is, whose, and
// from which public address it is connected (tailnet.go).
type Where struct {
	IP          string // the tailnet IP
	Device      string // its name in the tailnet
	DeviceOwner string // its Tailscale account
	PublicAddr  string // its public IP:port, or "relay <region>" if not direct
	Agent       string // the browser's User-Agent
}

// Modules, the parts of the page an entry can be about.
const (
	ModMinecraft = "minecraft"
	ModRequests  = "requests"
	ModRoles     = "roles"
	ModAccess    = "access"
	ModAudit     = "audit"
)

// Audit actions.
const (
	AuditRan       = "ran"
	AuditFailed    = "failed"
	AuditRefused   = "refused"
	AuditRequested = "requested"
	AuditApproved  = "approved"
	AuditRejected  = "rejected"
	AuditDone      = "done"
	AuditGranted   = "granted"    // a role, through the page
	AuditRevoked   = "revoked"    // a role, through the page
	AuditChanged   = "changed"    // a role, in Forgejo directly: who is unknown
	AuditBaseline  = "baseline"   // the role teams when the page first looked
	AuditNewDevice = "new device" // a person's first action from a device
	AuditViewed    = "viewed"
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
	minute map[string][]time.Time // per-minute limits' recent uses, by key; in memory only
	now    func() time.Time

	// chainKey keys the audit log's hashes. It comes from the page's env
	// file, which only root can read, so the database's own superuser can
	// edit rows but cannot make the chain agree again.
	chainKey []byte
	devices map[string]bool // "<user> <device>" pairs the audit log has, see knownDevice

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
	s := &store{db: db, now: time.Now, minute: map[string][]time.Time{}}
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

// allow counts one use of key ("command 12") against a limit of max a
// minute and reports whether it fits.
func (s *store) allow(key string, max int) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	recent := slices.DeleteFunc(slices.Clone(s.minute[key]), func(t time.Time) bool { return !t.After(now.Add(-time.Minute)) })
	if len(recent) >= max {
		s.minute[key] = recent
		return false
	}
	s.minute[key] = append(recent, now)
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
// for the Roles page's "last seen". Role changes come into the audit log
// from Forgejo itself (watchRoles).
func (s *store) seen(u User) {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, prev, err := scanSeen(s.db.QueryRow(`SELECT user_id, name, role, worlds, last FROM seen WHERE user_id = $1`, u.ID))
	if err == nil && prev.Role == u.Role && maps.Equal(prev.Worlds, u.Worlds) && prev.Name == u.Name && s.now().Sub(prev.Last) < seenWriteEvery {
		return
	}
	logErr(putSeen(s.db, u.ID, Seen{Name: u.Name, Role: u.Role, Worlds: u.Worlds, Last: s.stamp()}), "seen")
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
// service log too. A person's first entry from a device they have not used
// before is preceded by a "new device" entry: the line to look for when an
// account may be in the wrong hands.
func (s *store) audit(e Event) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if e.UserID != 0 && e.Device != "" && !s.knownDevice(e.UserID, e.Device) {
		s.insertEvent(Event{UserID: e.UserID, UserName: e.UserName, Module: ModAccess, Action: AuditNewDevice,
			Target: e.Device, Detail: "first action from this device", Where: e.Where})
	}
	s.insertEvent(e)
}

// knownDevice is whether the audit log has an entry by user from device,
// remembered once true. The caller holds mu.
func (s *store) knownDevice(user int64, device string) bool {
	key := fmt.Sprintf("%d %s", user, device)
	if s.devices[key] {
		return true
	}
	var one int
	err := s.db.QueryRow(`SELECT 1 FROM audit WHERE user_id = $1 AND device = $2 LIMIT 1`, user, device).Scan(&one)
	if err == nil {
		if s.devices == nil {
			s.devices = map[string]bool{}
		}
		s.devices[key] = true
		return true
	}
	return false
}

// chainLock is the advisory lock that makes reading the chain's head and
// adding to it one step, should two copies of the page ever run at once.
const chainLock = 0x61756469 // "audi"

// insertEvent is audit for a caller that holds mu.
func (s *store) insertEvent(e Event) {
	e.At, e.Version = s.stamp(), 2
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
		if err := tx.QueryRow(`INSERT INTO audit (`+eventColumns[len("id, "):]+`)
			VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,$18) RETURNING id`,
			e.At, e.UserID, e.UserName, e.Action, e.World, e.Detail, e.Result, e.Hash,
			e.Version, e.Module, e.Target, e.Before, e.After,
			e.IP, e.Device, e.DeviceOwner, e.PublicAddr, e.Agent).Scan(&e.ID); err != nil {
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
	// The hash goes to the service log too: one more copy of the chain
	// outside the database.
	log.Printf("audit: %s (#%d) from %s (%s, %s, %s) %s %s %s: %s [%.12s]",
		e.UserName, e.UserID, e.IP, e.Device, e.DeviceOwner, e.PublicAddr, e.Module, e.Action, e.Target, e.Detail, e.Hash)
	logErr(err, "audit")
}

// chainHash is HMAC-SHA256, keyed with chainKey, over the previous entry's
// hash and every field of e but its ID, JSON-encoded so no two different
// entries encode the same. Format 1 entries covered the fields they had;
// format 2 adds its own, the version among them, so an entry cannot be
// passed off as the other format.
func (s *store) chainHash(prev string, e Event) string {
	fields := []any{prev, e.At.UnixMicro(), e.UserID, e.UserName, e.Action, e.World, e.Detail, e.Result}
	if e.Version >= 2 {
		fields = append(fields, e.Version, e.Module, e.Target, e.Before, e.After,
			e.IP, e.Device, e.DeviceOwner, e.PublicAddr, e.Agent)
	}
	b, _ := json.Marshal(fields)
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

const eventColumns = `id, at, user_id, user_name, action, world, detail, result, hash,
	version, module, target, before, after, ip, device, device_owner, public_addr, agent`

func scanEvent(row interface{ Scan(...any) error }) (Event, error) {
	var e Event
	err := row.Scan(&e.ID, &e.At, &e.UserID, &e.UserName, &e.Action, &e.World, &e.Detail, &e.Result, &e.Hash,
		&e.Version, &e.Module, &e.Target, &e.Before, &e.After,
		&e.IP, &e.Device, &e.DeviceOwner, &e.PublicAddr, &e.Agent)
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

// EventFilter narrows the audit log. Empty fields match anything.
type EventFilter struct {
	Before       int64 // entries older than this ID; 0: from the newest
	User         int64
	Module       string
	Action       string
	Target       string // a format 1 entry's world counts as its target
	Device       string
	Since, Until time.Time
}

// events is up to limit audit entries matching f, newest first.
func (s *store) events(f EventFilter, limit int) []Event {
	s.mu.Lock()
	defer s.mu.Unlock()
	before := f.Before
	if before <= 0 {
		before = 1 << 62
	}
	since, until := f.Since, f.Until
	if until.IsZero() {
		until = time.Date(9999, 1, 1, 0, 0, 0, 0, time.UTC)
	}
	rows, err := s.db.Query(`SELECT `+eventColumns+` FROM audit
		WHERE id < $1 AND ($2 = 0 OR user_id = $2)
		AND ($3 = '' OR module = $3) AND ($4 = '' OR action = $4)
		AND ($5 = '' OR target = $5 OR world = $5) AND ($6 = '' OR device = $6)
		AND at >= $7 AND at < $8
		ORDER BY id DESC LIMIT $9`,
		before, f.User, f.Module, f.Action, f.Target, f.Device, since, until, limit)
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

// eventValues is every value column has in the audit log, sorted, for the
// filters' choices. column is one of a fixed few, never user input.
func (s *store) eventValues(column string) []string {
	switch column {
	case "module", "action", "device":
	case "target":
		column = "COALESCE(NULLIF(target, ''), world)"
	default:
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	rows, err := s.db.Query(`SELECT DISTINCT ` + column + ` AS v FROM audit WHERE ` + column + ` <> '' ORDER BY v`)
	if err != nil {
		logErr(err, "audit values")
		return nil
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var v string
		if rows.Scan(&v) == nil {
			out = append(out, v)
		}
	}
	return out
}

// eventUsers is everyone with an entry, by ID, with their latest username.
func (s *store) eventUsers() map[int64]string {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := map[int64]string{}
	rows, err := s.db.Query(`SELECT DISTINCT ON (user_id) user_id, user_name FROM audit ORDER BY user_id, id DESC`)
	if err != nil {
		logErr(err, "audit users")
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var id int64
		var name string
		if rows.Scan(&id, &name) == nil {
			out[id] = name
		}
	}
	return out
}

// memberships is the role teams' members as last seen: team -> user ID ->
// username.
func (s *store) memberships() (map[string]map[int64]string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	rows, err := s.db.Query(`SELECT team, user_id, user_name FROM memberships`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]map[int64]string{}
	for rows.Next() {
		var team, name string
		var id int64
		if err := rows.Scan(&team, &id, &name); err != nil {
			return nil, err
		}
		if out[team] == nil {
			out[team] = map[int64]string{}
		}
		out[team][id] = name
	}
	return out, rows.Err()
}

// setMembership records user id (name) as in team, or not.
func (s *store) setMembership(team string, id int64, name string, in bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	var err error
	if in {
		_, err = s.db.Exec(`INSERT INTO memberships VALUES ($1, $2, $3) ON CONFLICT DO NOTHING`, team, id, name)
	} else {
		_, err = s.db.Exec(`DELETE FROM memberships WHERE team = $1 AND user_id = $2`, team, id)
	}
	return err
}

// hasEvent is whether the audit log has any entry with module and action.
func (s *store) hasEvent(module, action string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	var one int
	return s.db.QueryRow(`SELECT 1 FROM audit WHERE module = $1 AND action = $2 LIMIT 1`, module, action).Scan(&one) == nil
}
