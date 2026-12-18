package main

import (
	"encoding/json"
	"os"
	"sync"
	"time"
)

// tailnet says which device a tailnet IP is, whose, and how it is
// connected, from a snapshot of `tailscale status` that the host writes
// every 30 seconds (modules/containers/admin.nix). A file rather than
// Tailscale's own socket: that socket can change the box's network, and the
// page needs to read four fields.
type tailnet struct {
	path string

	mu    sync.Mutex
	mtime time.Time
	byIP  map[string]Where
}

// tailnetDevice is one device as the host's jq filter writes it.
type tailnetDevice struct {
	IPs   []string `json:"ips"`
	Name  string   `json:"name"`
	Owner string   `json:"owner"`
	Addr  string   `json:"addr"`  // its public IP:port while connected directly
	Relay string   `json:"relay"` // the DERP region otherwise
}

// lookup is the device with tailnet IP ip, re-reading the snapshot when it
// changed. An IP it does not know (or no snapshot) gives only the IP.
func (t *tailnet) lookup(ip string) Where {
	w := Where{IP: ip}
	if t == nil || t.path == "" {
		return w
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if fi, err := os.Stat(t.path); err == nil && !fi.ModTime().Equal(t.mtime) {
		var devices []tailnetDevice
		if b, err := os.ReadFile(t.path); err == nil && json.Unmarshal(b, &devices) == nil {
			t.byIP, t.mtime = map[string]Where{}, fi.ModTime()
			for _, d := range devices {
				addr := d.Addr
				if addr == "" && d.Relay != "" {
					addr = "relay " + d.Relay
				}
				for _, a := range d.IPs {
					t.byIP[a] = Where{IP: a, Device: d.Name, DeviceOwner: d.Owner, PublicAddr: addr}
				}
			}
		}
	}
	if d, ok := t.byIP[ip]; ok {
		return d
	}
	return w
}
