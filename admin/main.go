// admin is the box's admin page: a layout with a side nav, and one page per
// thing it administers. So far that is Minecraft (minecraft.go).
//
// Forgejo does the people: caddy only lets members of the Forgejo
// organisation ORG in, and each user's role is the highest of the org's teams
// they are in (identity.go). The page keeps no accounts, only what waits on
// an approval and the audit log, in SQLite (store.go). See
// modules/containers/admin.nix.
//
// Environment:
//
//	WORLDS                    JSON list of worlds, see World
//	RCON_PASSWORD_<container> one per world
//	SCALER_URL                minecraft-scaler's /scale
//	TRIGGER_FILE              touched to have the host restart mc-router
//	ORG                       the Forgejo organisation whose teams are the roles
//	ADMIN_IDS                 comma-separated Forgejo user IDs that are always Admin
//	TRUSTED_PROXY             caddy's address; nothing else may send identity headers
//	FORGEJO_URL               for links to account settings and teams
//	FORGEJO_API               Forgejo inside the box, for display names and avatars
//	SIGN_OUT_URL              oauth2-proxy's sign-out
//	PGHOST, PGDATABASE, PGUSER, PGPASSWORD
//	                          the Postgres database (schema.sql): requests,
//	                          limits, the audit log
//	FORGEJO_TOKEN             an org owner's token, write:organization: the
//	                          Roles page changes team memberships with it
//	TAILNET_FILE              the host's snapshot of the tailnet's devices
//	AUDIT_KEY                 hex, 32 bytes or more: keys the audit log's hash chain
//	AUDIT_ANCHOR              a file outside the database holding the newest entry
//	OLD_STATE_FILE            the JSON file the page kept before Postgres,
//	                          imported once if it is there
//	LISTEN                    default :8080
package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type server struct {
	worlds    []World
	scalerURL string
	trigger   string
	rconPort  string
	pages     *pages
	store     *store

	org          string
	admins       []int64 // Forgejo user IDs
	trustedProxy string
	forgejoURL   string
	signOutURL   string

	// shortcut: one RCON command at a time across every world, so a wake,
	// a command and a sleep countdown never interleave. Fine for a handful
	// of admins; per-world locks if not.
	mu sync.Mutex
	tailnet *tailnet // which device a tailnet IP is (tailnet.go)
	forgejo *forgejo // the org's teams, for the Roles page (roles.go)
	// rolesMu keeps one role change or Forgejo comparison at a time.
	rolesMu sync.Mutex

	// sleeps holds the worlds the page woke, each with the countdown to
	// putting it back to sleep (minecraft.go, sleepLater). Under mu.
	sleeps map[string]*time.Timer

	// chainBroken is whether the audit log's hash chain failed its last check
	// (watchChain); /healthz reports it, so kuma alerts on a broken one.
	chainBroken atomic.Bool
}

func main() {
	s := &server{
		scalerURL: os.Getenv("SCALER_URL"),
		trigger:   os.Getenv("TRIGGER_FILE"),
		rconPort:  "25575",
		pages:     mustLoadPages(),

		org:          os.Getenv("ORG"),
		trustedProxy: os.Getenv("TRUSTED_PROXY"),
		forgejoURL:   os.Getenv("FORGEJO_URL"),
		signOutURL:   os.Getenv("SIGN_OUT_URL"),
	}
	for f := range strings.SplitSeq(os.Getenv("ADMIN_IDS"), ",") {
		if f = strings.TrimSpace(f); f == "" {
			continue
		}
		id, err := strconv.ParseInt(f, 10, 64)
		if err != nil {
			log.Fatalf("ADMIN_IDS: %q is not a Forgejo user ID", f)
		}
		s.admins = append(s.admins, id)
	}
	if s.org == "" || s.trustedProxy == "" || s.forgejoURL == "" {
		log.Fatal("need ORG, TRUSTED_PROXY and FORGEJO_URL")
	}
	directory = newPeople(os.Getenv("FORGEJO_API"), s.forgejoURL)
	var err error
	if s.store, err = openStore("", os.Getenv("OLD_STATE_FILE")); err != nil {
		log.Fatalf("database: %v", err)
	}
	if s.store.chainKey, err = hex.DecodeString(os.Getenv("AUDIT_KEY")); err != nil || len(s.store.chainKey) < 32 {
		log.Fatal("AUDIT_KEY: need at least 32 bytes, hex (openssl rand -hex 32)")
	}
	if s.store.anchor = os.Getenv("AUDIT_ANCHOR"); s.store.anchor == "" {
		log.Fatal("need AUDIT_ANCHOR")
	}
	if os.Getenv("FORGEJO_TOKEN") == "" || os.Getenv("FORGEJO_API") == "" {
		log.Fatal("need FORGEJO_API and FORGEJO_TOKEN")
	}
	s.forgejo = newForgejo(os.Getenv("FORGEJO_API"), os.Getenv("FORGEJO_TOKEN"), s.org)
	s.tailnet = &tailnet{path: os.Getenv("TAILNET_FILE")}
	if err := json.Unmarshal([]byte(os.Getenv("WORLDS")), &s.worlds); err != nil {
		log.Fatalf("WORLDS: %v", err)
	}
	for i, w := range s.worlds {
		s.worlds[i].password = os.Getenv("RCON_PASSWORD_" + w.Container)
		if w.Name == "" || s.worlds[i].password == "" {
			log.Fatalf("world %q: needs a name and RCON_PASSWORD_%s", w.Container, w.Container)
		}
	}
	if len(s.worlds) == 0 || s.scalerURL == "" || s.trigger == "" {
		log.Fatal("need WORLDS, SCALER_URL and TRIGGER_FILE")
	}
	addr := os.Getenv("LISTEN")
	if addr == "" {
		addr = ":8080"
	}
	go s.watchChain(time.Hour)
	go s.watchRoles(time.Minute)

	// A graceful stop: on SIGTERM (docker stop, a deploy, a reboot) take no
	// new requests, let those in flight finish, close the database, exit 0.
	// 8s, under docker's 10s before SIGKILL; a command still waking a world
	// by then is cut off, as it would have been anyway.
	srv := &http.Server{Addr: addr, Handler: s.routes()}
	stopping, _ := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	stopped := make(chan struct{})
	go func() {
		<-stopping.Done()
		log.Print("stopping: finishing the requests in flight")
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		defer cancel()
		if err := srv.Shutdown(ctx); err != nil {
			log.Printf("stopping: %v", err)
		}
		close(stopped)
	}()
	log.Printf("listening on %s", addr)
	if err := srv.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
	<-stopped
	s.sleepAll()
	s.store.db.Close()
	log.Print("stopped")
}

func (s *server) routes() http.Handler {
	// Everything but the health check and static files needs a signed-in
	// user with at least Readonly; some pages need more.
	app := http.NewServeMux()
	app.HandleFunc("GET /{$}", s.need(RoleReadonly, s.overview))
	app.HandleFunc("GET /minecraft", s.need(RoleReadonly, s.minecraftPage))
	app.HandleFunc("GET /minecraft/rcon", s.need(RoleReadonly, s.rconPage))
	app.HandleFunc("POST /minecraft/rcon", s.need(RoleReadonly, s.minecraftRCON))
	app.HandleFunc("GET /requests", s.need(RoleServer, s.requestsPage))
	app.HandleFunc("POST /requests/{id}/{verb}", s.need(RoleServer, s.decide))
	app.HandleFunc("GET /roles", s.need(RoleAdmin, s.rolesPage))
	app.HandleFunc("POST /roles/{verb}", s.need(RoleAdmin, s.changeRole))
	app.HandleFunc("GET /audit", s.need(RoleAdmin, s.auditPage))
	// A user with no role yet still gets their profile, to see why.
	app.HandleFunc("GET /profile", s.profilePage)
	app.HandleFunc("POST /profile/password-reset", s.requestReset)

	mux := http.NewServeMux()
	mux.Handle("GET /static/", http.FileServerFS(static))
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		if s.chainBroken.Load() {
			http.Error(w, "the audit log's hash chain does not check out, see /audit", http.StatusServiceUnavailable)
		}
	})
	mux.Handle("/", s.identify(app))
	// The sign-in cookie is on the parent domain, so every other site under
	// it is same-site and its Lax cookie rides along on their POSTs. This
	// refuses any POST that did not come from this origin.
	return http.NewCrossOriginProtection().Handler(s.securityHeaders(mux))
}

func (s *server) securityHeaders(h http.Handler) http.Handler {
	// Images from Forgejo too: people's avatars.
	csp := "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' " + s.forgejoURL +
		"; connect-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Security-Policy", csp)
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Referrer-Policy", "same-origin")
		h.ServeHTTP(w, r)
	})
}

// overview is the landing page: one card per section.
func (s *server) overview(w http.ResponseWriter, r *http.Request) {
	statuses := s.statuses(s.worldsFor(userFrom(r)))
	up := 0
	for _, st := range statuses {
		if st.Up {
			up++
		}
	}
	s.renderPage(w, r, "overview", page{
		Title: "Overview",
		Data: struct {
			WorldsUp, Worlds int
		}{up, len(statuses)},
	})
}
