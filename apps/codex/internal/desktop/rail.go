// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"cmp"
	"context"
	"crypto/subtle"
	_ "embed"
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"strings"

	"github.com/cyfr/codex/internal/shell"
)

// The rail's one page, style and script, each allowed by its hash alone,
// files of their own (assets/) that the vocabulary check reads. The page
// is the app's list of CYFRs beside the open one, or the foot under the
// page where the list holds none: main loads it, with the read token in its
// fragment, in a view of its own, and lays it out as either (states.js).
// What it does is read the list (/rail/list) and show it; every press is
// a navigation to an address main alone answers (states.js ACTS), never
// loaded, so the rail holds no credential that changes anything. With
// nobody signed in main loads it with no token for the list, which it does
// not read. The update's control it draws as /update/read says, by the
// token main gives it for that, signed in or not (update.go).
var (
	//go:embed assets/rail.css
	railStyle string
	//go:embed assets/rail.js
	railScript string
	//go:embed assets/rail.html
	railMarkup string

	railStyleText  = style(railStyle)
	railScriptText = strings.TrimSuffix(railScript, "\n")
)

var railPolicy = "default-src 'none'; script-src " + hash(railScriptText) + "; style-src " + hash(railStyleText) +
	"; connect-src 'self'; form-action 'none'; frame-ancestors 'none'; base-uri 'none'"

var railPage = `<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>CYFR</title><style>` + railStyleText + `</style>
` + strings.TrimSuffix(railMarkup, "\n") + `<script>` + railScriptText + `</script></html>`

// RailURL is the rail's address main loads, the read token in its
// fragment, which no request carries but the rail's own reads.
func (s *Service) RailURL() string { return shell.Origin + "/rail/#read=" + s.ReadToken }

// RailCYFR is one CYFR of the list as the rail shows it: its address, what
// this computer calls it (shell.ClientRecord.Name, a folder's its own), and
// whether it is the one open.
//
// On a box's screen (Service.Box) the first is This box: the entry its
// folder's reading made last, its address "" where none was made yet.
type RailCYFR struct {
	Home string `json:"cyfr"`
	Box  bool   `json:"box,omitempty"`
	Name string `json:"name,omitempty"`
	Open bool   `json:"open,omitempty"`
}

// railList is the rail's answer: the list in its order, and the change it
// shows, from 1, which the rail's next read names as seen (none, 0, is
// answered at once). Account is the person signed in to the app, at the
// rail's foot.
//
// On a box's screen Locked says no CYFR's device is unlocked, while which
// the rail offers no Forget (Service.Forget refuses it).
type railList struct {
	CYFRs   []RailCYFR `json:"cyfrs"`
	Account string     `json:"account,omitempty"`
	Locked  bool       `json:"locked,omitempty"`
	Seq     uint64     `json:"seq"`
	Error   string     `json:"error,omitempty"`
}

// rail serves the rail's page and its one read. A read carries the read
// token, which authorizes this read and nothing else: no route of the
// chooser's takes it (bootstrap), and the rail has no other. A read whose
// seen is the change shown now waits for the next change, a lock or the
// service's end, within chooserBound.
func (s *Service) rail(w http.ResponseWriter, r *http.Request) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("X-Frame-Options", "DENY")
	h.Set("Content-Security-Policy", railPolicy)
	if r.Host != shell.Listen {
		http.Error(w, "not this app's address", http.StatusMisdirectedRequest)
		return
	}
	if r.Method == http.MethodGet && r.URL.Path == "/rail/" {
		h.Set("Content-Type", "text/html; charset=utf-8")
		_, _ = io.WriteString(w, railPage)
		return
	}
	if r.URL.Path != "/rail/list" || r.Method != http.MethodPost {
		http.NotFound(w, r)
		return
	}
	if r.Header.Get("Origin") != shell.Origin {
		http.Error(w, "not from this app's pages", http.StatusForbidden)
		return
	}
	if r.Header.Get("Content-Type") != "application/json" {
		http.Error(w, "JSON is expected", http.StatusUnsupportedMediaType)
		return
	}
	var req struct {
		Token string `json:"token"`
		Seen  uint64 `json:"seen,omitempty"`
	}
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10))
	dec.DisallowUnknownFields()
	if dec.Decode(&req) != nil || dec.More() {
		http.Error(w, "JSON is expected", http.StatusBadRequest)
		return
	}
	if s.ReadToken == "" || subtle.ConstantTimeCompare([]byte(req.Token), []byte(s.ReadToken)) != 1 {
		http.Error(w, "not this app's rail", http.StatusForbidden)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), chooserBound)
	defer cancel()
	for {
		s.mu.Lock()
		seq, ended, woken := s.listed+1, s.ended, s.waitWoken()
		s.mu.Unlock()
		if ended {
			http.Error(w, "This CYFR app has ended.", http.StatusServiceUnavailable)
			return
		}
		if seq != req.Seen {
			break
		}
		select {
		case <-woken:
		case <-ctx.Done():
			return
		}
	}
	h.Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(s.railNow())
}

// railNow is the list as the rail shows it now: its folders' CYFRs and
// those elsewhere, in the order of what they are called. Reading
// it asks nothing of any CYFR or of Docker. On a box's screen This box is
// first, whatever the list holds, an unreadable list too: the CYFR its
// folder names at this reading (boxAt), no address where that cannot be
// read.
//
// Whose list it is, the list and the number of its change are one reading:
// whose is taken first, with the number, and where somebody signed in or
// out, or the list changed, while the file was read, it is read again. A
// change of account is a change of that number (changed), so no answer
// carries one account's list under another's name or number.
func (s *Service) railNow() railList {
	for {
		s.mu.Lock()
		seq, who := s.listed, s.who
		s.mu.Unlock()
		box, _ := s.boxAt()
		list, err := shell.HomeList{}, error(nil)
		switch {
		case s.Box != "":
			list, err = readList(s.Homes)
		case who != nil:
			list, err = readList(s.Accounts.homes(who.rec.Identifier))
		}
		s.mu.Lock()
		if s.listed != seq || s.who != who {
			s.mu.Unlock()
			continue
		}
		out := s.railOf(list, err, box)
		s.mu.Unlock()
		return out
	}
}

// readList reads a list of CYFRs, which a test stands in for to hold a read.
var readList = shell.Homes.Load

// railOf is list, read for the account signed in now, or err, as the rail
// shows it, under s.mu.
func (s *Service) railOf(list shell.HomeList, err error, box string) railList {
	out := railList{CYFRs: []RailCYFR{}, Seq: s.listed + 1, Locked: s.Box != "" && s.boxLocked()}
	if s.who != nil {
		out.Account = s.who.called()
	}
	if err != nil {
		out.Error = "This computer's list of CYFRs could not be read (" + err.Error() + ")."
	} else {
		for home, rec := range list.Homes {
			if box != "" && home == box {
				continue
			}
			name := called(rec)
			if rec.Project != "" && rec.Project == s.Box {
				// This box's folder made it at an address it names no more:
				// the folder's name is This box's.
				name = home
			}
			out.CYFRs = append(out.CYFRs, RailCYFR{Home: home, Name: name, Open: s.pages != nil && s.committed.Home == home})
		}
		slices.SortFunc(out.CYFRs, func(a, b RailCYFR) int {
			return cmp.Or(strings.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name)), strings.Compare(a.Home, b.Home))
		})
	}
	if s.Box != "" {
		out.CYFRs = append([]RailCYFR{{Home: box, Box: true, Open: box != "" && s.pages != nil && s.committed.Home == box}}, out.CYFRs...)
	}
	return out
}

// Readied is main's ready queued, in the app: from now on main is told, in
// the hold that changes it, whether the list of CYFRs of the account signed
// in holds any (tellList), and now where it does, main's own first state
// being that it holds none.
func (s *Service) Readied() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.Box != "" {
		return
	}
	s.listing = TypeUnlisted
	s.tellList()
}

// tellList tells main, under s.mu, whether the list of CYFRs of the account
// signed in holds any, where that changed since it was told last
// (TypeListed, TypeUnlisted): in the hold that changed it, so in its place
// among the other messages, after ready (Readied) and never once cyfr ends.
// With nobody signed in it holds none, and a list that cannot be read is
// told as one that does: the rail then says why.
func (s *Service) tellList() {
	if s.listing == "" || s.ended {
		return
	}
	typ := TypeUnlisted
	if s.who != nil {
		if list, err := s.Accounts.homes(s.who.rec.Identifier).Load(); err != nil || len(list.Homes) > 0 {
			typ = TypeListed
		}
	}
	if typ != s.listing {
		s.listing = typ
		s.Tell(Message{Type: typ})
	}
}

// boxLocked is whether no CYFR's device is unlocked on a box's screen,
// under s.mu.
func (s *Service) boxLocked() bool { return s.sh == nil || !unlocked(s.sh) }

// unlocked is whether sh's device is unlocked (shell.Shell.Unlocked), which
// a test stands in for: none of them reaches a CYFR that opens a channel.
var unlocked = (*shell.Shell).Unlocked

// changed says the list changed to every rail reading it, and to main
// where whether it holds any did (tellList), under s.mu. A box's lock and
// unlock come here too, and what an update shows goes with them
// (showUpdate).
func (s *Service) changed() {
	s.listed++
	s.wake()
	s.tellList()
	s.showUpdate()
}

// Forget forgets the CYFR at home on this computer, main's forget, which
// main sends once it left that CYFR: its entry is removed, and nothing of it
// is kept here. A CYFR
// open, and one the list does not hold, are not forgotten. On a box's
// screen none is while the box is locked (boxLocked), nor the CYFR open,
// nor This box, the CYFR its folder names at this reading (boxAt): where
// the folder cannot be read, no entry of that folder is.
func (s *Service) Forget(home string) {
	homes := s.homes()
	box, read := s.boxAt()
	list, err := homes.Load()
	s.mu.Lock()
	open := s.pages != nil && s.committed.Home == home
	this := s.Box != "" && (home == box || !read && list.Homes[home].Project == s.Box)
	refused := err != nil || open || this || s.Box != "" && s.boxLocked()
	s.mu.Unlock()
	if !refused {
		// A link given for it closes at once: nothing of its installation
		// key is held here from now on.
		s.unjoin(home)
		_ = homes.Forget(home)
	}
	s.mu.Lock()
	s.changed()
	s.mu.Unlock()
}

// Name calls the CYFR at home name on this computer, main's name.
func (s *Service) Name(home, name string) {
	_ = s.homes().Name(home, name)
	s.mu.Lock()
	s.changed()
	s.mu.Unlock()
}
