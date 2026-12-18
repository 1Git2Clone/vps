package main

import (
	"context"
	"fmt"
	"maps"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
)

// Role is what a user may do. Roles stack: each includes everything below it.
type Role int

const (
	RoleNone Role = iota
	RoleReadonly
	RoleInvites
	RoleServer
	RoleAdmin
)

// roles lists every role with its Forgejo team, lowest first. A team
// "<world>-<team>" (mc3-server-mgmt) grants that role on one world only;
// admin has no per-world form, since it also runs the page itself.
var roles = []struct {
	Role  Role
	Team  string // the team in the Forgejo organisation that grants it
	Label string
	About string
}{
	{RoleReadonly, "readonly", "Readonly", "Look, don't touch: help, who is on, the whitelist and banlist."},
	{RoleInvites, "invites", "Invites", "Readonly, plus adding up to 3 players a day to a whitelist. More adds than that, and every removal, wait for approval."},
	{RoleServer, "server-mgmt", "Server Management", "Invites with no limits, the everyday server commands (kick, ban, gamemode, tp, time, weather, chunky, spark…), and approving requests."},
	{RoleAdmin, "admin", "Admin", "Everything: op, stop, execute, any command not on a list, and the Roles and password reset pages."},
}

func (r Role) String() string {
	for _, x := range roles {
		if x.Role == r {
			return x.Label
		}
	}
	return "No role"
}

// User is who is asking, as oauth2-proxy and Forgejo say.
type User struct {
	ID     int64           // the Forgejo user ID: stable across renames, the identity
	Name   string          // the username, for logs and as a fallback for display
	Role   Role            // on every world, from the org-wide teams
	Worlds map[string]Role // per world, from "<world>-<team>" teams
	IP     string          // the tailnet IP the request came from, per caddy
	Agent  string          // the browser's User-Agent
}

func (u User) String() string { return fmt.Sprintf("%s (#%d)", u.Name, u.ID) }

// On is u's role on one world: the higher of the two.
func (u User) On(world string) Role { return max(u.Role, u.Worlds[world]) }

// Top is u's highest role anywhere, which pages and the nav go by. Each
// world's own checks use On.
func (u User) Top() Role {
	r := u.Role
	for _, x := range u.Worlds {
		r = max(r, x)
	}
	return r
}

// CanAnywhere reports whether u has at least need on SOME world. It decides
// which pages and nav entries u sees, never what u may do to a world: every
// world action checks On(world). (Admin is never per world, so for Admin
// the two agree.)
func (u User) CanAnywhere(need Role) bool { return u.Top() >= need }

// roleFrom reads the roles from the teams in groups. Forgejo sends a user's
// orgs as "org" and their teams as "org:team". Only worlds that exist count.
func roleFrom(groups []string, org string, worlds []string) (Role, map[string]Role) {
	best, per := RoleNone, map[string]Role{}
	for _, x := range roles {
		if slices.Contains(groups, org+":"+x.Team) {
			best = max(best, x.Role)
		}
		if x.Role == RoleAdmin {
			continue
		}
		for _, w := range worlds {
			if slices.Contains(groups, org+":"+w+"-"+x.Team) {
				per[w] = max(per[w], x.Role)
			}
		}
	}
	// A world role no higher than the org-wide one adds nothing.
	maps.DeleteFunc(per, func(_ string, r Role) bool { return r <= best })
	return best, per
}

type userKey struct{}

func userFrom(r *http.Request) User {
	u, _ := r.Context().Value(userKey{}).(User)
	return u
}

// identify reads the user from the headers caddy copies off oauth2-proxy's
// answer, and refuses anything that did not come through caddy: other
// containers share the proxy network and could send those headers
// themselves. Caddy itself drops any copy a client sent.
func (s *server) identify(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		host, _, _ := net.SplitHostPort(r.RemoteAddr)
		if s.trustedProxy != "" && host != s.trustedProxy {
			http.Error(w, "not through the proxy", http.StatusForbidden)
			return
		}
		// Only the headers caddy's copy_headers lists: it deletes a client's
		// copy of those, and of no others. -User is the sign-in's `sub`,
		// which Forgejo sets to the user's ID.
		id, err := strconv.ParseInt(r.Header.Get("X-Auth-Request-User"), 10, 64)
		name := r.Header.Get("X-Auth-Request-Preferred-Username")
		if err != nil || id <= 0 || name == "" {
			http.Error(w, "not signed in", http.StatusUnauthorized)
			return
		}
		var groups []string
		for _, v := range r.Header.Values("X-Auth-Request-Groups") {
			for g := range strings.SplitSeq(v, ",") {
				groups = append(groups, strings.TrimSpace(g))
			}
		}
		u := User{ID: id, Name: name, IP: clientIP(r), Agent: r.UserAgent()}
		u.Role, u.Worlds = roleFrom(groups, s.org, s.worldNames())
		// The seeded admins (infra.forgejoLoginEverywhere): a wrong team
		// membership cannot lock them out of the page that shows it.
		if slices.Contains(s.admins, id) {
			u.Role, u.Worlds = RoleAdmin, nil
		}
		s.store.seen(u)
		h.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), userKey{}, u)))
	})
}

// clientIP is who caddy says sent r: the last X-Forwarded-For entry, which
// caddy sets from the connection (a client's own copy is not trusted, as
// caddy has no trusted_proxies). Only caddy reaches the page (identify).
func clientIP(r *http.Request) string {
	xff := r.Header.Get("X-Forwarded-For")
	if i := strings.LastIndex(xff, ","); i >= 0 {
		xff = xff[i+1:]
	}
	if xff = strings.TrimSpace(xff); xff != "" {
		return xff
	}
	host, _, _ := net.SplitHostPort(r.RemoteAddr)
	return host
}

// auditAs records e as done by u, from where u's request came.
func (s *server) auditAs(u User, e Event) {
	e.UserID, e.UserName = u.ID, u.Name
	e.Where = s.tailnet.lookup(u.IP)
	e.Agent = u.Agent
	s.store.audit(e)
}

// need wraps a handler so only users with at least role reach it. A refusal
// goes in the audit log: someone tried a page above their role.
func (s *server) need(role Role, h http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		u := userFrom(r)
		if u.CanAnywhere(role) {
			h(w, r)
			return
		}
		s.auditAs(u, Event{Module: ModAccess, Action: AuditRefused, Target: r.Method + " " + r.URL.Path,
			Result: "needs " + role.String() + ", has " + u.Top().String()})
		w.WriteHeader(http.StatusForbidden)
		s.renderPage(w, r, "forbidden", page{Title: "Not allowed", Data: role})
	}
}
