package main

import (
	"fmt"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"
)

// invitePolicy is the Invites limits in plain words, shown wherever they
// apply. It must agree with the constants in store.go.
var invitePolicy = fmt.Sprintf(
	"You can add %d players a day to a whitelist yourself. After that, adds go to an approver, "+
		"and so does every removal. You can change the whitelist at most %d times a minute.",
	freeAddsPerDay, whitelistPerMin)

// runAsUser applies the roles to one RCON command: refuse it, run it, or
// turn it into a request for approval. It answers with plain text.
func (s *server) runAsUser(w http.ResponseWriter, u User, wd World, command string) {
	refuse := func(why string, code int, msg string) {
		s.auditAs(u, Event{Module: ModMinecraft, Action: AuditRefused, Target: wd.Name, Detail: command, Result: why})
		http.Error(w, msg, code)
	}
	need, action, player := classify(command)
	role := u.On(wd.Name)
	if role < need {
		refuse("needs "+need.String(), http.StatusForbidden,
			fmt.Sprintf("%q needs the %s role; on %s you have %s.", command, need, wd.Name, role))
		return
	}
	// Everyone, Admins too: the case this guards against is an account in
	// the wrong hands, and a role says nothing about that.
	if !s.store.allow(fmt.Sprintf("command %d", u.ID), commandsPerMin) {
		refuse("over the per-minute limit", http.StatusTooManyRequests,
			fmt.Sprintf("You can run %d commands a minute. Wait a minute and try again.", commandsPerMin))
		return
	}
	limited := action != ActionOther && role < RoleServer
	if limited && !s.store.allow(fmt.Sprintf("whitelist %d", u.ID), whitelistPerMin) {
		refuse("over the whitelist per-minute limit", http.StatusTooManyRequests,
			fmt.Sprintf("You can change the whitelist %d times a minute. Wait a minute and try again.", whitelistPerMin))
		return
	}

	// One command at a time (see server.mu). A second one, say from another
	// window, is refused rather than left hanging behind a world's wake.
	if !s.mu.TryLock() {
		refuse("another command was running", http.StatusConflict,
			"Another command is still running (a world may be waking up). Try again when it has finished.")
		return
	}
	defer s.mu.Unlock()
	if limited && (action == ActionWhitelistRemove || s.store.freeAddsLeft(u.ID) <= 0) {
		req := s.store.addRequest(Request{Kind: KindRCON, UserID: u.ID, UserName: u.Name, World: wd.Name, Command: command})
		why := "Removing a player needs approval."
		if action == ActionWhitelistAdd {
			why = fmt.Sprintf("You have used your %d adds for today, so this one needs approval.", freeAddsPerDay)
		}
		s.auditAs(u, Event{Module: ModRequests, Action: AuditRequested, Target: fmt.Sprintf("request #%d", req.ID),
			Detail: wd.Name + ": " + command})
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.WriteHeader(http.StatusAccepted)
		fmt.Fprintf(w, "%s\nSent as request #%d for %s. Someone with Server Management on %s will approve or reject it; your profile shows how it went.\n", why, req.ID, player, wd.Name)
		return
	}

	out, err := s.execute(wd, command)
	s.auditAs(u, commandEvent(wd.Name, command, out, err))
	if err == nil && limited {
		s.store.recordAdd(u.ID)
		out += fmt.Sprintf("\nYou have %d of %d adds left today.", s.store.freeAddsLeft(u.ID), freeAddsPerDay)
	}
	writeResult(w, out, err)
}

// commandEvent is the audit entry for a command that was run on world.
func commandEvent(world, command, out string, err error) Event {
	e := Event{Module: ModMinecraft, Action: AuditRan, Target: world, Detail: command, Result: out}
	if err != nil {
		e.Action, e.Result = AuditFailed, strings.TrimSpace(out+"\n"+err.Error())
	}
	return e
}

func writeResult(w http.ResponseWriter, out string, err error) {
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	if err != nil {
		w.WriteHeader(http.StatusBadGateway)
		fmt.Fprintf(w, "%s\n%v\n", out, err)
		return
	}
	fmt.Fprintln(w, out)
}

// requestsData is the Requests page.
type requestsData struct {
	Pending, Decided []Request
	CanResets        bool
}

func (s *server) requestsPage(w http.ResponseWriter, r *http.Request) {
	u := userFrom(r)
	visible := func(x Request) bool { return canDecide(u, x) }
	data := requestsData{
		Pending:   s.store.requests(func(x Request) bool { return visible(x) && x.Status == StatusPending }),
		Decided:   s.store.requests(func(x Request) bool { return visible(x) && x.Status != StatusPending }),
		CanResets: u.CanAnywhere(RoleAdmin),
	}
	if len(data.Decided) > 20 {
		data.Decided = data.Decided[:20]
	}
	s.renderPage(w, r, "requests", page{Title: "Requests", Data: data})
}

// decide handles approve, reject and done on one request, then goes back to
// the Requests page. Whitelist requests (approve or reject) need Server
// Management; password resets (done or reject) need Admin.
func (s *server) decide(w http.ResponseWriter, r *http.Request) {
	u := userFrom(r)
	id, err := strconv.Atoi(r.PathValue("id"))
	if err != nil {
		http.Error(w, "bad request id", http.StatusBadRequest)
		return
	}
	found, ok := s.store.get(id)
	if !ok {
		http.Error(w, "no such request", http.StatusNotFound)
		return
	}
	verbs := map[string]map[string]string{
		KindRCON:          {"approve": StatusApproved, "reject": StatusRejected},
		KindPasswordReset: {"done": StatusDone, "reject": StatusRejected},
	}
	verb := r.PathValue("verb")
	status := verbs[found.Kind][verb]
	if !canDecide(u, found) || status == "" {
		http.Error(w, "not allowed", http.StatusForbidden)
		return
	}
	req, ok := s.store.claim(id, found.Kind, u, status)
	if !ok {
		http.Error(w, "that request is already decided", http.StatusConflict)
		return
	}
	what := "password reset"
	if req.Kind == KindRCON {
		what = req.Command
	}
	e := Event{Module: ModRequests, Action: status, Target: fmt.Sprintf("request #%d", id),
		Detail: fmt.Sprintf("by %s (#%d): %s", req.UserName, req.UserID, what)}
	if req.World != "" {
		e.Detail = fmt.Sprintf("by %s (#%d): %s: %s", req.UserName, req.UserID, req.World, what)
	}
	if status != StatusApproved {
		s.auditAs(u, e)
	} else if wd, ok := s.world(req.World); !ok { // canDecide checked the world
		s.store.finish(id, StatusFailed, "that world no longer exists")
		e.Action, e.Result = AuditFailed, "that world no longer exists"
		s.auditAs(u, e)
	} else {
		s.mu.Lock()
		out, err := s.execute(wd, req.Command)
		s.mu.Unlock()
		if err != nil {
			s.store.finish(id, StatusFailed, out+"\n"+err.Error())
			e.Action, e.Result = AuditFailed, strings.TrimSpace(out+"\n"+err.Error())
		} else {
			s.store.finish(id, StatusApproved, out)
			e.Result = out
		}
		s.auditAs(u, e)
	}
	http.Redirect(w, r, "/requests", http.StatusSeeOther)
}

// profileData is the profile page.
type profileData struct {
	About        string
	Roles        []roleWorlds
	PasswordURL  string
	ResetPending bool
	Mine         []Request
}

// roleWorlds is one role a user holds and the worlds they hold it on, with
// what it lets them run.
type roleWorlds struct {
	Role     Role
	Worlds   []string
	Commands commandsData
}

func (s *server) profilePage(w http.ResponseWriter, r *http.Request) {
	u := userFrom(r)
	mine := s.store.requests(func(x Request) bool { return x.UserID == u.ID })
	data := profileData{
		PasswordURL:  s.forgejoURL + "/user/settings/account",
		ResetPending: slices.ContainsFunc(mine, func(x Request) bool { return x.Kind == KindPasswordReset && x.Status == StatusPending }),
		Mine:         mine,
	}
	// Highest role first, each with its worlds.
	for _, wd := range s.worldsFor(u) {
		role := u.On(wd.Name)
		i := slices.IndexFunc(data.Roles, func(x roleWorlds) bool { return x.Role == role })
		if i < 0 {
			data.Roles = append(data.Roles, roleWorlds{Role: role, Commands: s.commandsFor(u, role)})
			i = len(data.Roles) - 1
		}
		data.Roles[i].Worlds = append(data.Roles[i].Worlds, wd.Name)
	}
	slices.SortFunc(data.Roles, func(a, b roleWorlds) int { return int(b.Role - a.Role) })
	// One role on every world: say what it means. Otherwise the cards below
	// say it per world, and one line here would be wrong for some of them.
	if len(data.Roles) == 1 && len(data.Roles[0].Worlds) == len(s.worlds) {
		for _, x := range roles {
			if x.Role == data.Roles[0].Role {
				data.About = x.About
			}
		}
	} else if len(data.Roles) > 0 {
		data.About = "Your role depends on the world; each one is below."
	}
	s.renderPage(w, r, "profile", page{Title: "Profile", Data: data})
}

// requestReset files a password reset request, one pending at a time.
func (s *server) requestReset(w http.ResponseWriter, r *http.Request) {
	u := userFrom(r)
	pending := s.store.requests(func(x Request) bool {
		return x.UserID == u.ID && x.Kind == KindPasswordReset && x.Status == StatusPending
	})
	if len(pending) == 0 {
		req := s.store.addRequest(Request{Kind: KindPasswordReset, UserID: u.ID, UserName: u.Name})
		s.auditAs(u, Event{Module: ModRequests, Action: AuditRequested, Target: fmt.Sprintf("request #%d", req.ID), Detail: "password reset"})
	}
	http.Redirect(w, r, "/profile", http.StatusSeeOther)
}

// rolesData is the Roles page.
type rolesData struct {
	Roles   []roleRow
	Worlds  []string
	Users   []seenRow
	Org     string
	Members []memberRow // per Forgejo, as of the last look (roles.go)
	Teams   []string    // every role team, for the grant form
}

type roleRow struct {
	Label, Team, About, TeamURL string
	PerWorld                    bool
}

type seenRow struct {
	ID     int64
	Name   string
	Role   Role
	Worlds []Role // per rolesData.Worlds; RoleNone where the org-wide role holds
	Last   time.Time
}

func (s *server) rolesPage(w http.ResponseWriter, r *http.Request) {
	data := rolesData{Org: s.org, Worlds: s.worldNames(), Members: s.memberRows(), Teams: s.roleTeams()}
	for i := len(roles) - 1; i >= 0; i-- {
		x := roles[i]
		data.Roles = append(data.Roles, roleRow{x.Label, x.Team, x.About, s.forgejoURL + "/org/" + s.org + "/teams/" + x.Team, x.Role != RoleAdmin})
	}
	for id, seen := range s.store.seenUsers() {
		row := seenRow{ID: id, Name: seen.Name, Role: seen.Role, Last: seen.Last}
		for _, w := range data.Worlds {
			row.Worlds = append(row.Worlds, seen.Worlds[w])
		}
		data.Users = append(data.Users, row)
	}
	slices.SortFunc(data.Users, func(a, b seenRow) int { return b.Last.Compare(a.Last) })
	s.renderPage(w, r, "roles", page{Title: "Roles", Data: data})
}

// canDecide is whether u may decide x: Server Management on its world for a
// command, Admin for a password reset.
func canDecide(u User, x Request) bool {
	if x.Kind == KindRCON {
		return u.On(x.World) >= RoleServer
	}
	return u.CanAnywhere(RoleAdmin)
}

// pendingFor is how many requests u could decide right now, for the nav.
func (s *server) pendingFor(u User) int {
	return len(s.store.requests(func(x Request) bool { return x.Status == StatusPending && canDecide(u, x) }))
}
