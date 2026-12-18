package main

import (
	"log"
	"net/http"
	"strconv"
	"time"
)

const auditPageSize = 100

// auditData is the audit log page: one page of entries, newest first.
type auditData struct {
	Events []Event
	User   int64 // the user filtered on, or 0
	Older  int64 // the before= for the next page, or 0 at the end
	// The hash chain's state: entries checked, and the first broken one
	// (0: none; -1: the check itself failed).
	Checked int
	Broken  int64
}

// auditPage shows the audit log, Admin only. ?user=<id> narrows it to one
// person; ?before=<id> pages back.
func (s *server) auditPage(w http.ResponseWriter, r *http.Request) {
	user, _ := strconv.ParseInt(r.URL.Query().Get("user"), 10, 64)
	before, _ := strconv.ParseInt(r.URL.Query().Get("before"), 10, 64)
	data := auditData{Events: s.store.events(before, user, auditPageSize), User: user}
	data.Checked, data.Broken = s.store.verifyChain()
	s.chainBroken.Store(data.Broken != 0)
	if len(data.Events) == auditPageSize {
		data.Older = data.Events[len(data.Events)-1].ID
	}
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
