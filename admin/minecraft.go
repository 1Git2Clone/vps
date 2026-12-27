package main

import (
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

// World is one Minecraft server, as modules/containers/admin.nix describes it
// in WORLDS. Everything but the password comes from the Nix config, so the
// page cannot disagree with what the box runs.
type World struct {
	Name      string   `json:"name"`      // mc1
	Container string   `json:"container"` // minecraft
	Hosts     []string `json:"hosts"`     // what players type, from mc-router's mapping
	Pack      string   `json:"pack"`      // the pack's own name
	Minecraft string   `json:"minecraft"` // game version
	Fabric    string   `json:"fabric"`    // loader version
	Memory    string   `json:"memory"`    // max heap
	MOTD      string   `json:"motd"`
	RCON      string   `json:"rcon"` // host:port; empty means <container>:25575
	password  string
}

// WorldStatus is a world plus what RCON says about it right now.
type WorldStatus struct {
	World
	Up         bool
	Online     int
	MaxPlayers int
	Players    []string
}

// wakeTries times wakeEvery is how long a woken world gets to answer RCON:
// three minutes, mc-router's AUTO_SCALE_WEBHOOK_WAKE_TIMEOUT.
var (
	wakeTries = 90
	wakeEvery = 2 * time.Second
)

// sleepAfter is how long a world the page woke stays up after the last
// command run on it, so a run of commands wakes it once, not each time.
var sleepAfter = 10 * time.Minute

var listReply = regexp.MustCompile(`There are (\d+) of a max of (\d+) players online:\s*(.*)`)

// status asks one world who is on. A sleeping world's container does not
// exist, so its name does not resolve and it reads as down.
func (s *server) status(wd World) WorldStatus {
	st := WorldStatus{World: wd}
	out, err := s.rcon(wd, "list", 2*time.Second)
	if err != nil {
		return st
	}
	st.Up = true
	if m := listReply.FindStringSubmatch(out); m != nil {
		st.Online, _ = strconv.Atoi(m[1])
		st.MaxPlayers, _ = strconv.Atoi(m[2])
		for _, p := range strings.Split(m[3], ",") {
			if p = strings.TrimSpace(p); p != "" {
				st.Players = append(st.Players, p)
			}
		}
	}
	return st
}

// statuses asks the given worlds at once.
func (s *server) statuses(worlds []World) []WorldStatus {
	out := make([]WorldStatus, len(worlds))
	var wg sync.WaitGroup
	for i, wd := range worlds {
		wg.Go(func() { out[i] = s.status(wd) })
	}
	wg.Wait()
	return out
}

// minecraftData is what the Minecraft page renders.
type minecraftData struct {
	Worlds []WorldStatus
}

func (s *server) minecraftPage(w http.ResponseWriter, r *http.Request) {
	s.renderPage(w, r, "minecraft", page{
		Title: "Minecraft",
		Data:  minecraftData{Worlds: s.statuses(s.worldsFor(userFrom(r)))},
	})
}

// rconData is what the RCON screen renders: the user's worlds for the
// picker, each with what they may run there, and the one a card's "Manage
// world" asked for (?world=mc2), else the first.
type rconData struct {
	Worlds   []rconWorld
	Selected string
}

type rconWorld struct {
	World
	Commands commandsData
}

func (s *server) rconPage(w http.ResponseWriter, r *http.Request) {
	u := userFrom(r)
	var data rconData
	for _, wd := range s.worldsFor(u) {
		data.Worlds = append(data.Worlds, rconWorld{wd, s.commandsFor(u, u.On(wd.Name))})
	}
	if wd, ok := s.worldFor(u, r.URL.Query().Get("world")); ok {
		data.Selected = wd.Name
	} else if len(data.Worlds) > 0 {
		data.Selected = data.Worlds[0].Name
	}
	s.renderPage(w, r, "rcon", page{Title: "RCON", Data: data})
}

func (s *server) world(name string) (World, bool) {
	for _, w := range s.worlds {
		if w.Name == name {
			return w, true
		}
	}
	return World{}, false
}

func (s *server) worldNames() []string {
	names := make([]string, len(s.worlds))
	for i, w := range s.worlds {
		names[i] = w.Name
	}
	return names
}

// worldsFor is the worlds u has any role on; the rest are not shown to them.
func (s *server) worldsFor(u User) []World {
	var out []World
	for _, w := range s.worlds {
		if u.On(w.Name) >= RoleReadonly {
			out = append(out, w)
		}
	}
	return out
}

// worldFor is world name, if u may see it.
func (s *server) worldFor(u User, name string) (World, bool) {
	w, ok := s.world(name)
	return w, ok && u.On(name) >= RoleReadonly
}

// minecraftRCON runs one command on a world and answers with its output as
// plain text.
func (s *server) minecraftRCON(w http.ResponseWriter, r *http.Request) {
	wd, ok := s.worldFor(userFrom(r), r.FormValue("world"))
	command := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(r.FormValue("command")), "/"))
	if !ok || command == "" || strings.ContainsAny(command, "\r\n") {
		http.Error(w, "pick a world and type one command", http.StatusBadRequest)
		return
	}
	s.runAsUser(w, userFrom(r), wd, command)
}

// execute wakes the world if asleep, runs the command, and reloads the allowlist
// after a whitelist change. The caller holds s.mu. A world the page woke goes
// back to sleep sleepAfter after its last command (sleepLater).
func (s *server) execute(wd World, command string) (string, error) {
	var notes []string
	woke := false
	if !s.isUp(wd) {
		notes = append(notes, wd.Name+" was asleep, waking it")
		if err := s.wake(wd); err != nil {
			return strings.Join(notes, "\n"), err
		}
		woke = true
	}

	out, runErr := s.rcon(wd, command, 5*time.Second)
	if runErr == nil {
		notes = append(notes, out)
		f := strings.Fields(command)
		if len(f) >= 2 && f[0] == "whitelist" && (f[1] == "add" || f[1] == "remove") {
			notes = append(notes, s.reloadAllowlist())
		}
	}

	if woke || s.sleeps[wd.Name] != nil {
		s.sleepLater(wd)
		notes = append(notes, fmt.Sprintf("%s stays up for %s after the last command, then goes back to sleep if nobody is on", wd.Name, sleepAfter))
	}
	return strings.Join(notes, "\n"), runErr
}

// sleepLater (re)starts the countdown to putting wd back to sleep. The
// caller holds s.mu.
func (s *server) sleepLater(wd World) {
	if t := s.sleeps[wd.Name]; t != nil {
		t.Stop()
	}
	if s.sleeps == nil {
		s.sleeps = map[string]*time.Timer{}
	}
	s.sleeps[wd.Name] = time.AfterFunc(sleepAfter, func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		s.sleepNow(wd)
	})
}

// sleepNow puts wd back to sleep, unless someone is on: then mc-router,
// which saw them join, puts it to sleep once they leave. The caller holds
// s.mu.
func (s *server) sleepNow(wd World) {
	delete(s.sleeps, wd.Name)
	if st := s.status(wd); st.Up && (st.Online > 0 || st.MaxPlayers == 0) {
		log.Printf("%s: someone is on, leaving it up for mc-router to put to sleep", wd.Name)
		return
	}
	if err := s.scale(wd, "down"); err != nil {
		log.Printf("could not put %s back to sleep: %v", wd.Name, err)
		return
	}
	log.Printf("%s: back to sleep, %s after the page's last command", wd.Name, sleepAfter)
}

// sleepAll puts every world the page woke back to sleep now, for a stop:
// their countdowns would die with the process and leave them up.
func (s *server) sleepAll() {
	s.mu.Lock()
	defer s.mu.Unlock()
	for name, t := range s.sleeps {
		t.Stop()
		if wd, ok := s.world(name); ok {
			s.sleepNow(wd)
		}
	}
}

func (s *server) addr(wd World) string {
	if wd.RCON != "" {
		return wd.RCON
	}
	return net.JoinHostPort(wd.Container, s.rconPort)
}

func (s *server) rcon(wd World, command string, dial time.Duration) (string, error) {
	c, err := dialRCON(s.addr(wd), wd.password, dial)
	if err != nil {
		return "", err
	}
	defer c.Close()
	return c.Run(command)
}

func (s *server) isUp(wd World) bool {
	c, err := dialRCON(s.addr(wd), wd.password, 2*time.Second)
	if err != nil {
		return false
	}
	c.Close()
	return true
}

// wake asks minecraft-scaler to start the world, then waits for RCON, which
// answers once the server is ready.
func (s *server) wake(wd World) error {
	if err := s.scale(wd, "up"); err != nil {
		return err
	}
	for range wakeTries {
		if s.isUp(wd) {
			return nil
		}
		time.Sleep(wakeEvery)
	}
	// Started but never ready: stop it rather than leave it holding a slot.
	s.scale(wd, "down")
	return errors.New(wd.Name + " started but RCON did not answer within three minutes")
}

// scale sends minecraft-scaler what mc-router sends it.
func (s *server) scale(wd World, action string) error {
	body := fmt.Sprintf(`{"action":%q,"backend":%q}`, action, wd.Container+":25565")
	client := http.Client{Timeout: 5 * time.Minute}
	resp, err := client.Post(s.scalerURL, "application/json", strings.NewReader(body))
	if err != nil {
		return err
	}
	resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusOK, http.StatusAccepted:
		return nil
	case http.StatusConflict:
		return errors.New(wd.Name + " did not start: two worlds are already up, or a backup is running")
	default:
		return fmt.Errorf("minecraft-scaler answered %s", resp.Status)
	}
}

// playersOnline counts players on every world that is up. A world that is up
// but whose count cannot be read counts as one, so an unknown never reads as
// "nobody is on".
func (s *server) playersOnline() int {
	total := 0
	for _, st := range s.statuses(s.worlds) {
		switch {
		case !st.Up:
		case st.MaxPlayers == 0:
			total++
		default:
			total += st.Online
		}
	}
	return total
}

// reloadAllowlist asks the host to restart mc-router, which reads who may
// wake a world only at start, unless someone is on: the restart drops them.
// The host watches the trigger file's mtime (a systemd .path unit).
func (s *server) reloadAllowlist() string {
	if s.playersOnline() > 0 {
		return "someone may be online, so mc-router was not restarted; the change reaches it at its next restart"
	}
	f, err := os.OpenFile(s.trigger, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err == nil {
		err = f.Close()
	}
	if err != nil {
		return "could not signal the mc-router restart: " + err.Error()
	}
	return "mc-router is restarting to pick up the whitelist"
}
