package main

import (
	"encoding/json"
	"errors"
	"log"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"time"
)

// Invite limits for the Invites role. The page states them in plain words
// (see invitePolicy in requests.go), so change both together.
const (
	freeAddsPerDay  = 3
	whitelistPerMin = 3
	seenWriteEvery  = 5 * time.Minute
	keepDecidedFor  = 30 * 24 * time.Hour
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

// state is everything the page keeps: no accounts or roles (Forgejo has
// those), only what waits on a decision and what the limits count.
type state struct {
	NextID   int                   `json:"nextId"`
	Requests []Request             `json:"requests"`
	Adds     map[int64][]time.Time `json:"adds"` // whitelist adds that ran without approval, per user ID
	Seen     map[int64]Seen        `json:"seen"` // per user ID
}

// store is the state behind one lock, written to a JSON file after every
// change (write to a temp file, then rename, so a crash never leaves half a
// file). shortcut: the whole file per write; fine for a handful of users,
// a real database if it ever grows past that.
type store struct {
	mu     sync.Mutex
	path   string
	st     state
	minute map[int64][]time.Time // whitelist actions per user ID, in memory only
	now    func() time.Time
}

func openStore(path string) (*store, error) {
	s := &store{path: path, now: time.Now, minute: map[int64][]time.Time{}}
	b, err := os.ReadFile(path)
	switch {
	case errors.Is(err, os.ErrNotExist):
	case err != nil:
		return nil, err
	default:
		if err := json.Unmarshal(b, &s.st); err != nil {
			return nil, err
		}
	}
	if s.st.Adds == nil {
		s.st.Adds = map[int64][]time.Time{}
	}
	if s.st.Seen == nil {
		s.st.Seen = map[int64]Seen{}
	}
	return s, nil
}

// save writes the state; the caller holds mu.
func (s *store) save() {
	b, err := json.MarshalIndent(s.st, "", "  ")
	if err == nil {
		tmp := s.path + ".tmp"
		if err = os.WriteFile(tmp, b, 0o600); err == nil {
			err = os.Rename(tmp, filepath.Clean(s.path))
		}
	}
	if err != nil {
		log.Printf("store: %v", err)
	}
}

func within(ts []time.Time, since time.Time) []time.Time {
	return slices.DeleteFunc(slices.Clone(ts), func(t time.Time) bool { return !t.After(since) })
}

// allowWhitelistAction counts one whitelist action against the per-minute
// limit and reports whether it fits.
func (s *store) allowWhitelistAction(user int64) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	recent := within(s.minute[user], now.Add(-time.Minute))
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
	return freeAddsPerDay - len(within(s.st.Adds[user], s.now().Add(-24*time.Hour)))
}

func (s *store) recordAdd(user int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.st.Adds[user] = append(within(s.st.Adds[user], s.now().Add(-24*time.Hour)), s.now())
	s.save()
}

func (s *store) addRequest(r Request) Request {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.st.NextID++
	r.ID, r.Created, r.Status = s.st.NextID, s.now(), StatusPending
	// Decided requests older than a month go; pending ones stay.
	cutoff := s.now().Add(-keepDecidedFor)
	s.st.Requests = slices.DeleteFunc(s.st.Requests, func(x Request) bool {
		return x.Status != StatusPending && x.Decided.Before(cutoff)
	})
	s.st.Requests = append(s.st.Requests, r)
	s.save()
	return r
}

// requests returns those keep says to, newest first.
func (s *store) requests(keep func(Request) bool) []Request {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out []Request
	for i := len(s.st.Requests) - 1; i >= 0; i-- {
		if keep(s.st.Requests[i]) {
			out = append(out, s.st.Requests[i])
		}
	}
	return out
}

func (s *store) get(id int) (Request, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, r := range s.st.Requests {
		if r.ID == id {
			return r, true
		}
	}
	return Request{}, false
}

// claim moves a pending request to decided by user, so two people deciding
// at once cannot both run it. It returns the request as it was.
func (s *store) claim(id int, kind string, u User, status string) (Request, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := range s.st.Requests {
		r := &s.st.Requests[i]
		if r.ID == id && r.Kind == kind && r.Status == StatusPending {
			prev := *r
			r.Status, r.DeciderID, r.DeciderName, r.Decided = status, u.ID, u.Name, s.now()
			s.save()
			return prev, true
		}
	}
	return Request{}, false
}

// finish records how an approved command went.
func (s *store) finish(id int, status, result string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := range s.st.Requests {
		if s.st.Requests[i].ID == id {
			s.st.Requests[i].Status, s.st.Requests[i].Result = status, result
			s.save()
			return
		}
	}
}

// seen notes that u used the page, at most once per seenWriteEvery each.
func (s *store) seen(u User) {
	s.mu.Lock()
	defer s.mu.Unlock()
	prev, ok := s.st.Seen[u.ID]
	if ok && prev.Name == u.Name && prev.Role == u.Role && maps.Equal(prev.Worlds, u.Worlds) && s.now().Sub(prev.Last) < seenWriteEvery {
		return
	}
	s.st.Seen[u.ID] = Seen{Name: u.Name, Role: u.Role, Worlds: u.Worlds, Last: s.now()}
	s.save()
}

func (s *store) seenUsers() map[int64]Seen {
	s.mu.Lock()
	defer s.mu.Unlock()
	return maps.Clone(s.st.Seen)
}
