package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
)

// fakeTeams is Forgejo's org teams API, in memory: what roles.go calls.
type fakeTeams struct {
	mu    sync.Mutex
	teams map[string]int64   // name -> id
	in    map[int64][]fjUser // team id -> members
	users map[string]fjUser  // login -> user
	token string             // the only one it accepts
	calls []string           // "PUT /teams/3/members/ivy", for tests that care
}

func newFakeTeams(t *testing.T) (*fakeTeams, string) {
	f := &fakeTeams{teams: map[string]int64{}, in: map[int64][]fjUser{}, users: map[string]fjUser{}, token: "tok"}
	for _, u := range []as{admin, manager, inviter, reader, nobody, seeded} {
		f.users[u.name] = fjUser{ID: u.id, Login: u.name}
	}
	for i, name := range []string{"Owners", "readonly", "invites", "server-mgmt", "admin"} {
		f.teams[name] = int64(i + 1)
	}
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	return f, srv.URL
}

// put sets who is in team, as someone working in Forgejo directly would.
func (f *fakeTeams) put(team string, members ...as) {
	f.mu.Lock()
	defer f.mu.Unlock()
	var us []fjUser
	for _, m := range members {
		us = append(us, fjUser{ID: m.id, Login: m.name})
	}
	f.in[f.teams[team]] = us
}

func (f *fakeTeams) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if r.Header.Get("Authorization") != "token "+f.token {
		http.Error(w, "no", http.StatusUnauthorized)
		return
	}
	f.calls = append(f.calls, r.Method+" "+strings.TrimPrefix(r.URL.Path, "/api/v1"))
	p := strings.Split(strings.TrimPrefix(r.URL.Path, "/api/v1/"), "/")
	switch {
	case r.Method == "GET" && len(p) == 3 && p[0] == "orgs" && p[2] == "teams":
		var out []fjTeam
		if r.URL.Query().Get("page") == "1" {
			for name, id := range f.teams {
				out = append(out, fjTeam{ID: id, Name: name})
			}
		}
		json.NewEncoder(w).Encode(out)
	case r.Method == "POST" && len(p) == 3 && p[0] == "orgs" && p[2] == "teams":
		var body struct{ Name string }
		json.NewDecoder(r.Body).Decode(&body)
		id := int64(len(f.teams) + 1)
		f.teams[body.Name] = id
		w.WriteHeader(http.StatusCreated)
		json.NewEncoder(w).Encode(fjTeam{ID: id, Name: body.Name})
	case r.Method == "GET" && len(p) == 3 && p[0] == "teams" && p[2] == "members":
		id, _ := strconv.ParseInt(p[1], 10, 64)
		out := []fjUser{}
		if r.URL.Query().Get("page") == "1" {
			out = append(out, f.in[id]...)
		}
		json.NewEncoder(w).Encode(out)
	case len(p) == 4 && p[0] == "teams" && p[2] == "members":
		id, _ := strconv.ParseInt(p[1], 10, 64)
		u, ok := f.users[p[3]]
		if !ok {
			http.NotFound(w, r)
			return
		}
		f.in[id] = slices.DeleteFunc(f.in[id], func(x fjUser) bool { return x.ID == u.ID })
		if r.Method == "PUT" {
			f.in[id] = append(f.in[id], u)
		}
		w.WriteHeader(http.StatusNoContent)
	case r.Method == "GET" && len(p) == 2 && p[0] == "users":
		u, ok := f.users[p[1]]
		if !ok {
			http.NotFound(w, r)
			return
		}
		json.NewEncoder(w).Encode(u)
	default:
		http.Error(w, fmt.Sprintf("fake Forgejo has no %s %s", r.Method, r.URL.Path), http.StatusNotImplemented)
	}
}

// members is who the fake has in team, by login.
func (f *fakeTeams) members(team string) []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []string
	for _, u := range f.in[f.teams[team]] {
		out = append(out, u.Login)
	}
	slices.Sort(out)
	return out
}
