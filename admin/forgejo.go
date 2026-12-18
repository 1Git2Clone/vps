package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"time"
)

// forgejo is Forgejo's API as the Roles page uses it: the organisation's
// teams and their members. The token belongs to an owner of the org and has
// write:organization; it can change who is in which team and nothing else.
type forgejo struct {
	api    string // http://forgejo:4242, inside the box
	token  string
	org    string
	client http.Client
}

func newForgejo(api, token, org string) *forgejo {
	return &forgejo{api: api, token: token, org: org, client: http.Client{Timeout: 10 * time.Second}}
}

type fjUser struct {
	ID    int64  `json:"id"`
	Login string `json:"login"`
}

type fjTeam struct {
	ID   int64  `json:"id"`
	Name string `json:"name"`
}

var errNotFound = errors.New("not found")

// call does one API request and decodes a JSON answer into out, if given.
func (f *forgejo) call(method, path string, body, out any) error {
	var rd io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return err
		}
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, f.api+"/api/v1"+path, rd)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "token "+f.token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := f.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	switch {
	case resp.StatusCode == http.StatusNotFound:
		return errNotFound
	case resp.StatusCode >= 300:
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 500))
		return fmt.Errorf("Forgejo answered %s to %s %s: %s", resp.Status, method, path, msg)
	case out != nil:
		return json.NewDecoder(resp.Body).Decode(out)
	}
	return nil
}

// allPages fetches every page of a list.
func allPages[T any](f *forgejo, path string) ([]T, error) {
	var all []T
	for page := 1; ; page++ {
		var got []T
		if err := f.call("GET", fmt.Sprintf("%s?limit=50&page=%d", path, page), nil, &got); err != nil {
			return nil, err
		}
		all = append(all, got...)
		if len(got) < 50 {
			return all, nil
		}
	}
}

// teams is the org's teams by name.
func (f *forgejo) teams() (map[string]int64, error) {
	list, err := allPages[fjTeam](f, "/orgs/"+url.PathEscape(f.org)+"/teams")
	if err != nil {
		return nil, err
	}
	out := map[string]int64{}
	for _, t := range list {
		out[t.Name] = t.ID
	}
	return out, nil
}

func (f *forgejo) members(team int64) ([]fjUser, error) {
	return allPages[fjUser](f, fmt.Sprintf("/teams/%d/members", team))
}

func (f *forgejo) addMember(team int64, login string) error {
	return f.call("PUT", fmt.Sprintf("/teams/%d/members/%s", team, url.PathEscape(login)), nil, nil)
}

func (f *forgejo) removeMember(team int64, login string) error {
	return f.call("DELETE", fmt.Sprintf("/teams/%d/members/%s", team, url.PathEscape(login)), nil, nil)
}

// createTeam makes a role team with access to nothing, as the org's own
// role teams are: membership is all it is for.
func (f *forgejo) createTeam(name string) (int64, error) {
	var t fjTeam
	err := f.call("POST", "/orgs/"+url.PathEscape(f.org)+"/teams", map[string]any{
		"name":                      name,
		"description":               "Admin page role (managed from admin.<domain>/roles)",
		"permission":                "read",
		"units":                     []string{},
		"includes_all_repositories": false,
		"can_create_org_repo":       false,
	}, &t)
	return t.ID, err
}

func (f *forgejo) user(login string) (fjUser, error) {
	var u fjUser
	err := f.call("GET", "/users/"+url.PathEscape(login), nil, &u)
	return u, err
}
