package main

import (
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Person is how a Forgejo user looks: their display name and avatar, from
// their public Forgejo profile. Only for showing: the username stays the
// identity, since anyone can pick any display name.
type Person struct {
	ID      int64  // the Forgejo user ID
	Name    string // the username, as Forgejo has it now
	Display string // the display name, or the username if none
	Avatar  string // a URL on Forgejo, or "" for a letter
}

// Initial is the letter avatar for someone with no picture.
func (p Person) Initial() string {
	r := []rune(p.Display)
	if len(r) == 0 {
		return "?"
	}
	return strings.ToUpper(string(r[0]))
}

// Renamed is whether the display name differs from the username, so a page
// should show both.
func (p Person) Renamed() bool { return p.Display != p.Name }

const personFresh = 5 * time.Minute

// people asks Forgejo's API who someone is, and remembers each answer (or
// failure) for personFresh, so a renamed user shows up within minutes. With
// no api it only knows usernames (and in tests).
type people struct {
	api    string // Forgejo, inside the box: http://forgejo:4242
	public string // Forgejo's public URL; an avatar must be under it
	client http.Client

	mu    sync.Mutex
	known map[int64]cachedPerson
}

type cachedPerson struct {
	Person
	at time.Time
}

// directory is the server's people, for the "person" template func.
var directory *people

func newPeople(api, public string) *people {
	return &people{api: api, public: public, client: http.Client{Timeout: 2 * time.Second}, known: map[int64]cachedPerson{}}
}

// get is user id as Forgejo shows them now; name is the username we last
// knew, for when Forgejo cannot say.
func (p *people) get(id int64, name string) Person {
	plain := Person{ID: id, Name: name, Display: name}
	if p == nil || p.api == "" || id <= 0 {
		return plain
	}
	p.mu.Lock()
	c, ok := p.known[id]
	p.mu.Unlock()
	if !ok || time.Since(c.at) >= personFresh {
		c = cachedPerson{p.fetch(id), time.Now()}
		p.mu.Lock()
		p.known[id] = c
		p.mu.Unlock()
	}
	if c.Name == "" { // Forgejo did not answer: what we knew
		return plain
	}
	return c.Person
}

// fetch looks user id up with /api/v1/users/search?uid=, which needs no
// token for a public profile. Anything else (a private profile, Forgejo
// down) is a Person with no Name.
func (p *people) fetch(id int64) Person {
	none := Person{ID: id}
	resp, err := p.client.Get(p.api + "/api/v1/users/search?uid=" + strconv.FormatInt(id, 10))
	if err != nil {
		return none
	}
	defer resp.Body.Close()
	var found struct {
		Data []struct {
			ID        int64  `json:"id"`
			Login     string `json:"login"`
			FullName  string `json:"full_name"`
			AvatarURL string `json:"avatar_url"`
		} `json:"data"`
	}
	if resp.StatusCode != http.StatusOK || json.NewDecoder(resp.Body).Decode(&found) != nil ||
		len(found.Data) != 1 || found.Data[0].ID != id || found.Data[0].Login == "" {
		return none
	}
	u := found.Data[0]
	plain := Person{ID: id, Name: u.Login, Display: u.Login}
	if d := strings.TrimSpace(u.FullName); d != "" {
		plain.Display = d
	}
	// Only Forgejo's own images: the CSP allows nothing else anyway.
	if strings.HasPrefix(u.AvatarURL, p.public+"/") {
		plain.Avatar = u.AvatarURL
	}
	return plain
}
