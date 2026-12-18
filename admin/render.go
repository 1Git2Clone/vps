package main

import (
	"bytes"
	"embed"
	"fmt"
	"html/template"
	"io/fs"
	"log"
	"net/http"
	"path"
	"strings"
	"time"
)

//go:embed templates
var templateFS embed.FS

//go:embed static
var static embed.FS

// navItem is one entry in the side nav. Adding a section is a page template,
// a handler, and a line here; a screen inside a section is a child.
// Need hides an entry from anyone below that role; the handler checks again.
type navItem struct {
	Path, Label, Icon string
	Need              Role
	Children          []navItem
	Badge             int // a count shown beside the label, e.g. pending requests
}

var nav = []navItem{
	{Path: "/", Label: "Overview", Icon: "home", Need: RoleReadonly},
	{Path: "/minecraft", Label: "Minecraft", Icon: "cube", Need: RoleReadonly, Children: []navItem{
		{Path: "/minecraft/rcon", Label: "RCON", Icon: "terminal", Need: RoleReadonly},
	}},
	{Path: "/requests", Label: "Requests", Icon: "inbox", Need: RoleServer},
	{Path: "/roles", Label: "Roles", Icon: "users", Need: RoleAdmin},
	{Path: "/audit", Label: "Audit log", Icon: "shield", Need: RoleAdmin},
}

// navFor is the nav as u may see it.
func navFor(items []navItem, u User, pending int) []navItem {
	var out []navItem
	for _, it := range items {
		if !u.CanAnywhere(it.Need) {
			continue
		}
		it.Children = navFor(it.Children, u, pending)
		if it.Path == "/requests" {
			it.Badge = pending
		}
		out = append(out, it)
	}
	return out
}

// page is what every page template gets: the layout reads Title, Path, User
// and the links; the page's own "content" block reads Data.
type page struct {
	Title      string
	Path       string
	Nav        []navItem
	User       User
	Me         Person // how User looks: display name and avatar
	SignOutURL string
	Data       any
}

// pages holds one template set per page: the layout and every partial, plus
// that page's own file, which defines "content". One set per page because
// each page defines the same block name.
type pages struct {
	sets map[string]*template.Template
}

var funcs = template.FuncMap{
	"join": strings.Join,
	// person is how a username looks. shortcut: reads the one package-level
	// directory, since FuncMaps are fixed at parse time; fine with one server.
	"person": func(id int64, name string) Person { return directory.get(id, name) },
	"ago": func(t time.Time) string {
		d := time.Since(t).Round(time.Minute)
		switch {
		case d < time.Minute:
			return "just now"
		case d < time.Hour:
			return fmt.Sprintf("%d min ago", int(d.Minutes()))
		case d < 48*time.Hour:
			return fmt.Sprintf("%d h ago", int(d.Hours()))
		}
		return t.Format("2 Jan 2006")
	},
	"roleLabel": func(r Role) string { return r.String() },
	"freeAdds":  func() int { return freeAddsPerDay },
	// navLink pairs a nav entry with the current path for the "nav-link"
	// partial, which cannot reach the page's own fields from inside a range.
	// auditChoice is one filter's select on the audit page.
	"auditChoice": func(id, name, label string, values []string, selected string) any {
		return struct {
			ID, Name, Label string
			Values          []string
			Selected        string
		}{id, name, label, values, selected}
	},
	"navLink": func(item navItem, current string) any {
		return struct {
			Item    navItem
			Current string
		}{item, current}
	},
}

func mustLoadPages() *pages {
	files, err := fs.Glob(templateFS, "templates/pages/*.html")
	if err != nil || len(files) == 0 {
		log.Fatalf("no page templates: %v", err)
	}
	p := &pages{sets: map[string]*template.Template{}}
	for _, f := range files {
		name := strings.TrimSuffix(path.Base(f), ".html")
		p.sets[name] = template.Must(template.New(name).Funcs(funcs).ParseFS(templateFS,
			"templates/layout.html", "templates/partials/*.html", f))
	}
	return p
}

// render executes a page inside the layout, for the user r carries. It
// renders to a buffer first, so a template error is a clean 500 rather than
// half a page.
func (s *server) renderPage(w http.ResponseWriter, r *http.Request, name string, data page) {
	data.User = userFrom(r)
	data.Me = directory.get(data.User.ID, data.User.Name)
	data.Path = r.URL.Path
	data.Nav = navFor(nav, data.User, s.pendingFor(data.User))
	data.SignOutURL = s.signOutURL
	s.pages.execute(w, name, "layout", data)
}

func (p *pages) execute(w http.ResponseWriter, set, name string, data any) {
	t, ok := p.sets[set]
	if !ok {
		http.Error(w, "no such page", http.StatusInternalServerError)
		return
	}
	var buf bytes.Buffer
	if err := t.ExecuteTemplate(&buf, name, data); err != nil {
		log.Printf("render %s/%s: %v", set, name, err)
		http.Error(w, "template error", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	buf.WriteTo(w)
}
