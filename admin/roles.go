package main

import (
	"fmt"
	"log"
	"maps"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"
)

// Roles are Forgejo team memberships (identity.go). The Roles page grants
// and revokes them through Forgejo's API, so the audit log says who changed
// whose role; and watchRoles compares Forgejo with the page's copy every
// minute, so a change made in Forgejo directly is logged too, as made
// there by someone the page cannot name.

// roleTeams is every team that grants a role: the org-wide ones, and one
// per world for each role but Admin.
func (s *server) roleTeams() []string {
	var out []string
	for _, x := range roles {
		out = append(out, x.Team)
		if x.Role == RoleAdmin {
			continue
		}
		for _, w := range s.worldNames() {
			out = append(out, w+"-"+x.Team)
		}
	}
	return out
}

// forgejoActor is who a change made in Forgejo directly is logged as.
var forgejoActor = User{Name: "Forgejo"}

// watchRoles runs syncRoles now and every so often.
func (s *server) watchRoles(every time.Duration) {
	for {
		s.rolesMu.Lock()
		if err := s.syncRoles(); err != nil {
			log.Printf("roles: %v", err)
		}
		s.rolesMu.Unlock()
		time.Sleep(every)
	}
}

// syncRoles reads the role teams from Forgejo, logs every difference from
// the page's copy as a change made in Forgejo, and updates the copy. The
// first time, with no copy yet, it logs what it found as the baseline. The
// caller holds rolesMu.
func (s *server) syncRoles() error {
	ids, err := s.forgejo.teams()
	if err != nil {
		return err
	}
	live := map[string]map[int64]string{}
	for _, team := range s.roleTeams() {
		id, ok := ids[team]
		if !ok {
			continue
		}
		members, err := s.forgejo.members(id)
		if err != nil {
			return fmt.Errorf("team %s: %w", team, err)
		}
		live[team] = map[int64]string{}
		for _, m := range members {
			live[team][m.ID] = m.Login
		}
	}
	stored, err := s.store.memberships()
	if err != nil {
		return err
	}

	if !s.store.hasEvent(ModRoles, AuditBaseline) {
		var lines []string
		for _, team := range slices.Sorted(maps.Keys(live)) {
			var names []string
			for id, name := range live[team] {
				names = append(names, fmt.Sprintf("%s (#%d)", name, id))
				if err := s.store.setMembership(team, id, name, true); err != nil {
					return err
				}
			}
			slices.Sort(names)
			lines = append(lines, team+": "+strings.Join(names, ", "))
		}
		s.store.audit(Event{UserName: forgejoActor.Name, Module: ModRoles, Action: AuditBaseline, Target: s.org,
			Detail: "the role teams when the page first looked", After: strings.Join(lines, "\n")})
		return nil
	}

	for team, members := range live {
		for id, name := range members {
			if _, ok := stored[team][id]; !ok {
				s.logOutsideChange(team, id, name, true)
			}
		}
	}
	for team, members := range stored {
		for id, name := range members {
			if _, ok := live[team][id]; !ok {
				s.logOutsideChange(team, id, name, false)
			}
		}
	}
	return nil
}

// logOutsideChange records, and copies, a membership change made in
// Forgejo directly.
func (s *server) logOutsideChange(team string, id int64, name string, in bool) {
	before := s.teamsOf(id)
	if err := s.store.setMembership(team, id, name, in); err != nil {
		log.Printf("roles: %v", err)
		return
	}
	verb := "removed from"
	if in {
		verb = "added to"
	}
	s.store.audit(Event{UserName: forgejoActor.Name, Module: ModRoles, Action: AuditChanged,
		Target: fmt.Sprintf("%s (#%d)", name, id),
		Detail: verb + " " + team + " in Forgejo, not through this page; who did it is unknown",
		Before: before, After: s.teamsOf(id)})
}

// teamsOf is the role teams user id is in, per the page's copy, in words.
func (s *server) teamsOf(id int64) string {
	stored, err := s.store.memberships()
	if err != nil {
		return "unknown"
	}
	var teams []string
	for team, members := range stored {
		if _, ok := members[id]; ok {
			teams = append(teams, team)
		}
	}
	if len(teams) == 0 {
		return "none"
	}
	slices.Sort(teams)
	return strings.Join(teams, ", ")
}

// changeRole handles the Roles page's grant and revoke forms.
func (s *server) changeRole(w http.ResponseWriter, r *http.Request) {
	u := userFrom(r)
	verb := r.PathValue("verb")
	if verb != "grant" && verb != "revoke" {
		http.NotFound(w, r)
		return
	}
	grant := verb == "grant"
	team := r.FormValue("team")
	if !slices.Contains(s.roleTeams(), team) {
		http.Error(w, "no such role team", http.StatusBadRequest)
		return
	}

	s.rolesMu.Lock()
	defer s.rolesMu.Unlock()
	// Anything changed in Forgejo since the last look is logged first, so
	// this change's "before" is the truth.
	if err := s.syncRoles(); err != nil {
		http.Error(w, "could not read the roles from Forgejo: "+err.Error(), http.StatusBadGateway)
		return
	}

	var target fjUser
	if grant {
		login := strings.TrimSpace(r.FormValue("user"))
		var err error
		if target, err = s.forgejo.user(login); err != nil {
			http.Error(w, fmt.Sprintf("no Forgejo user %q", login), http.StatusBadRequest)
			return
		}
	} else {
		id, _ := strconv.ParseInt(r.FormValue("id"), 10, 64)
		stored, _ := s.store.memberships()
		name, ok := stored[team][id]
		if !ok {
			http.Error(w, "they are not in that team", http.StatusBadRequest)
			return
		}
		target = fjUser{ID: id, Login: name}
		if id == u.ID && team == "admin" {
			http.Error(w, "you cannot remove your own Admin role here; another Admin can, or Forgejo", http.StatusForbidden)
			return
		}
	}

	ids, err := s.forgejo.teams()
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	teamID, exists := ids[team]
	if !exists && grant { // a per-world team nobody has had yet
		if teamID, err = s.forgejo.createTeam(team); err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
	}
	before := s.teamsOf(target.ID)
	if grant {
		err = s.forgejo.addMember(teamID, target.Login)
	} else {
		err = s.forgejo.removeMember(teamID, target.Login)
	}
	e := Event{Module: ModRoles, Action: AuditGranted, Target: fmt.Sprintf("%s (#%d)", target.Login, target.ID),
		Detail: team, Before: before}
	if !grant {
		e.Action = AuditRevoked
	}
	if err != nil {
		e.Action, e.Result, e.After = AuditFailed, err.Error(), before
		s.auditAs(u, e)
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	if err := s.store.setMembership(team, target.ID, target.Login, grant); err != nil {
		log.Printf("roles: %v", err)
	}
	e.After = s.teamsOf(target.ID)
	s.auditAs(u, e)
	http.Redirect(w, r, "/roles", http.StatusSeeOther)
}

// memberRow is one person on the Roles page, with the role teams they are
// in, per the page's copy of Forgejo.
type memberRow struct {
	ID    int64
	Name  string
	Teams []string
}

func (s *server) memberRows() []memberRow {
	stored, err := s.store.memberships()
	if err != nil {
		log.Printf("roles: %v", err)
		return nil
	}
	byID := map[int64]*memberRow{}
	for team, members := range stored {
		for id, name := range members {
			if byID[id] == nil {
				byID[id] = &memberRow{ID: id, Name: name}
			}
			byID[id].Teams = append(byID[id].Teams, team)
		}
	}
	var out []memberRow
	for _, m := range byID {
		slices.Sort(m.Teams)
		out = append(out, *m)
	}
	slices.SortFunc(out, func(a, b memberRow) int { return strings.Compare(a.Name, b.Name) })
	return out
}
