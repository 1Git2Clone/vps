package main

import (
	"log"
	"net/http"
	"net/url"
	"strconv"
	"time"
)

const auditPageSize = 100

// auditData is the audit log page: one page of entries, newest first, the
// filters they went through and the choices for each.
type auditData struct {
	Events []Event
	Filter auditForm
	// Choices for the filters: every value the log has.
	Modules, Actions, Targets, Devices []string
	Users                              map[int64]string
	Older                              string // the query for the next page, or ""
	// The hash chain's state: entries checked, and the first broken one
	// (0: none; -1: the check itself failed).
	Checked int
	Broken  int64
}

// auditForm is the filter form as submitted, to fill it back in.
type auditForm struct {
	User                                         int64
	Module, Action, Target, Device, Since, Until string
}

// auditPage shows the audit log, Admin only, filtered by the query:
// user=<id>, module, action, target, device, since and until (dates,
// UTC, until inclusive), before=<id> to page back. Viewing it is itself
// logged, with the filters used.
func (s *server) auditPage(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	form := auditForm{Module: q.Get("module"), Action: q.Get("action"), Target: q.Get("target"),
		Device: q.Get("device"), Since: q.Get("since"), Until: q.Get("until")}
	form.User, _ = strconv.ParseInt(q.Get("user"), 10, 64)
	f := EventFilter{User: form.User, Module: form.Module, Action: form.Action, Target: form.Target, Device: form.Device}
	f.Before, _ = strconv.ParseInt(q.Get("before"), 10, 64)
	if t, err := time.Parse(time.DateOnly, form.Since); err == nil {
		f.Since = t
	}
	if t, err := time.Parse(time.DateOnly, form.Until); err == nil {
		f.Until = t.AddDate(0, 0, 1)
	}

	data := auditData{
		Events: s.store.events(f, auditPageSize), Filter: form,
		Modules: s.store.eventValues("module"), Actions: s.store.eventValues("action"),
		Targets: s.store.eventValues("target"), Devices: s.store.eventValues("device"),
		Users: s.store.eventUsers(),
	}
	if len(data.Events) == auditPageSize {
		next := url.Values{}
		for k, v := range q {
			next[k] = v
		}
		next.Set("before", strconv.FormatInt(data.Events[len(data.Events)-1].ID, 10))
		data.Older = "?" + next.Encode()
	}
	data.Checked, data.Broken = s.store.verifyChain()
	s.chainBroken.Store(data.Broken != 0)
	q.Del("before")
	s.auditAs(userFrom(r), Event{Module: ModAudit, Action: AuditViewed, Target: "audit log", Detail: q.Encode()})
	s.renderPage(w, r, "audit", page{Title: "Audit log", Data: data})
}

// watchChain checks the audit log's hash chain now and every so often, for
// /healthz. A broken chain, or one that cannot be read, is logged each time.
func (s *server) watchChain(every time.Duration) {
	for {
		n, broken := s.store.verifyChain()
		s.chainBroken.Store(broken != 0)
		if broken != 0 {
			log.Printf("AUDIT LOG: hash chain broken at entry %d (-1: could not read it); %d entries before it check out", broken, n)
		}
		time.Sleep(every)
	}
}
