package main

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

func fakeForgejo(t *testing.T, calls *atomic.Int32) *httptest.Server {
	f := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.URL.Path != "/api/v1/users/search" {
			http.NotFound(w, r)
			return
		}
		switch r.URL.Query().Get("uid") {
		case "10":
			fmt.Fprint(w, `{"ok":true,"data":[{"id":10,"login":"alice","full_name":"Alice <b>A</b>","avatar_url":"https://git.example/avatars/abc"}]}`)
		case "12":
			fmt.Fprint(w, `{"ok":true,"data":[{"id":12,"login":"ivy-new","full_name":"","avatar_url":"https://evil.example/x.png"}]}`)
		default:
			fmt.Fprint(w, `{"ok":true,"data":[]}`) // private, or no such user
		}
	}))
	t.Cleanup(f.Close)
	return f
}

func TestPeople(t *testing.T) {
	var calls atomic.Int32
	p := newPeople(fakeForgejo(t, &calls).URL, "https://git.example")

	if got := p.get(10, "alice"); got.Display != "Alice <b>A</b>" || got.Avatar != "https://git.example/avatars/abc" || !got.Renamed() {
		t.Errorf("alice: %+v", got)
	}
	// Renamed in Forgejo since: the current username, no off-site avatar.
	if got := p.get(12, "ivy"); got.Name != "ivy-new" || got.Display != "ivy-new" || got.Avatar != "" || got.Renamed() {
		t.Errorf("ivy (renamed, no display name, off-site avatar): %+v", got)
	}
	if got := p.get(77, "private"); got.Display != "private" || got.Avatar != "" {
		t.Errorf("private: %+v", got)
	}
	p.get(10, "alice")
	p.get(77, "private")
	if calls.Load() != 3 {
		t.Errorf("Forgejo asked %d times, want 3 (answers are cached)", calls.Load())
	}
	if got := (*people)(nil).get(5, "bob"); got.Display != "bob" {
		t.Errorf("no directory: %+v", got)
	}
}

func TestDisplayNamesOnPages(t *testing.T) {
	h, _ := upServer(t)
	var calls atomic.Int32
	directory = newPeople(fakeForgejo(t, &calls).URL, "https://git.example")

	body := admin.do(h, "GET", "/profile", nil).Body.String()
	for _, want := range []string{
		"Alice &lt;b&gt;A&lt;/b&gt;</h2>",            // escaped, as the heading
		`<div class="muted">alice</div>`,             // the username below
		`<img src="https://git.example/avatars/abc"`, // the avatar
	} {
		if !strings.Contains(body, want) {
			t.Errorf("profile lacks %q", want)
		}
	}
	if rec := admin.do(h, "GET", "/", nil); !strings.Contains(rec.Header().Get("Content-Security-Policy"), "img-src 'self' https://git.example;") {
		t.Errorf("CSP: %q", rec.Header().Get("Content-Security-Policy"))
	}

	// In a list, a renamed user shows the username too.
	inviter.rcon(h, "mc1", "whitelist remove Steve")
	admin.do(h, "POST", "/requests/1/reject", nil)
	body = admin.do(h, "GET", "/requests", nil).Body.String()
	if !strings.Contains(body, "Alice &lt;b&gt;A&lt;/b&gt; <span class=\"muted\">(alice)</span>") {
		t.Error("requests should name the decider as display name (username)")
	}
}
