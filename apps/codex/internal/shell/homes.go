// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"time"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/link"
)

// DeviceDir is this user's device folder, ~/.cyfr/device, a box's screen's:
// the key's record (holder.json), the account being made beside it, and the
// list of CYFRs (homes.json), one key for the user, admitted at each CYFR on
// its own. AppDir is the CYFR app's, ~/.cyfr/app, with a folder for each
// account signed in there (desktop.Accounts). Each is made when it is not
// there and kept private to this account each time it is used
// (privateFolder).
func DeviceDir() (string, error) { return private(DeviceFolder()) }

func AppDir() (string, error) { return private(AppFolder()) }

func private(dir string, err error) (string, error) {
	if err != nil {
		return "", err
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	if err := privateFolder(dir); err != nil {
		return "", fmt.Errorf("%s is not this account's alone (%v)", dir, err)
	}
	return dir, nil
}

// DeviceFolder is DeviceDir's path and AppFolder AppDir's, made or not.
func DeviceFolder() (string, error) { return ownFolder("device") }

func AppFolder() (string, error) { return ownFolder("app") }

func ownFolder(name string) (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".cyfr", name), nil
}

// ClientRecord is this device's standing at one CYFR of the list (Homes):
// the folder a CYFR on this computer is set up in (Project), and the client
// that CYFR admitted this device's key as, with the certificate it connects
// under there. Generation is the list's count of changes
// (HomeList.Generations) when this entry came to be or its admission last
// changed: a writer bound to another writes nothing. Link is the link of a
// CYFR reached through it, whose private address is the entry's, and
// InstallKey the installation key this computer is let onto that CYFR's
// device list by (link.NewInstallKey): both are kept from the link's paste
// on, before that CYFR lets this computer in, so the request this computer
// shows stays the same until the entry is forgotten. Link is the link alone
// (link.Reach), or an invitation's link whole (link.Invite), its code
// kept from its paste, so that a quit before the device's hello brought
// it loses nothing (Join), and Invited when it was pasted; the code goes
// once that hello is admitted or refused for good (spend), with the entry,
// for a newer invitation's, or once it is older than any invitation lives
// (InvitationLife), when the CYFR never answered for it. It is never shown
// or logged: the list's file is this user's alone (Homes). Admitted is that
// the CYFR let this device in under the entry once, kept when its client
// goes (forget, Homes.Readmit), and read of an older list's entry that
// holds a client (Load): an entry never let in goes with the
// invitation it came with (Selection.Unlist). Name is what this computer
// calls that CYFR, the person's own name for it or the one it was given as
// it was added (HomeList.name), "" for a folder's, which its folder names.
// Home is the id of a folder's CYFR where its address does not tell it from
// another that was set up there before it (desktop.Local.Home), "" anywhere
// else: the entry is that CYFR's alone.
type ClientRecord struct {
	Project     string          `json:"project,omitempty"`
	Home        string          `json:"home,omitempty"`
	Link        string          `json:"link,omitempty"`
	InstallKey  string          `json:"install_key,omitempty"`
	ClientID    string          `json:"client_id,omitempty"`
	Certificate json.RawMessage `json:"certificate,omitempty"`
	Generation  uint64          `json:"generation"`
	Name        string          `json:"name,omitempty"`
	Invited     time.Time       `json:"invited,omitzero"`
	Admitted    bool            `json:"admitted,omitempty"`
}

// InvitationLife is how long an invitation lives from the moment it is
// made, as a CYFR makes one (Sanctum.Invitations): a code kept longer than
// this since its paste can admit nobody, so the entry keeps it no longer.
const InvitationLife = 7 * 24 * time.Hour

// ClientStore keeps this device's ClientRecord at one CYFR. Update reads
// the record, lets change edit it and writes it in one step, when change
// answers true, so no writer saves a copy read before another's write.
// Unlist takes the entry off the list where that CYFR never let this device
// in under it, while still answers true in the write's hold.
type ClientStore interface {
	Load() (ClientRecord, error)
	Update(change func(*ClientRecord) bool) error
	Unlist(still func() bool) error
}

// HomesVersion is the one version of the list's file; a file of another
// is refused, never rewritten.
const HomesVersion = 1

// HomeList is the list of CYFRs as its file holds it: each by its address
// in its one spelling (account.CanonicalHome), the one whose selection
// was committed last, if any, and Generations, a count that only goes up,
// moved by every entry coming to be or going and every change of an
// entry's admission (its client, or whether it holds a certificate). Gone
// is that count as each address's entry went, so an address whose entry
// came and went since a writer read it is not the address it read.
type HomeList struct {
	Version     int                     `json:"version"`
	Homes       map[string]ClientRecord `json:"homes"`
	Last        string                  `json:"last,omitempty"`
	Generations uint64                  `json:"generations"`
	Gone        map[string]uint64       `json:"gone,omitempty"`
}

// at is the count as the list holds it for home: its entry's, the count as
// its last entry went, or 0 for an address that never had one.
func (l *HomeList) at(home string) uint64 {
	if rec, held := l.Homes[home]; held {
		return rec.Generation
	}
	return l.Gone[home]
}

// remove takes the entry at home out of the list, moving the count.
func (l *HomeList) remove(home string) {
	if _, held := l.Homes[home]; !held {
		return
	}
	delete(l.Homes, home)
	l.Generations++
	if l.Gone == nil {
		l.Gone = map[string]uint64{}
	}
	l.Gone[home] = l.Generations
	if l.Last == home {
		l.Last = ""
	}
}

// name gives every CYFR elsewhere that has no name one of its own: CYFR, then
// CYFR 2 and on, the first no other entry has, in the order of their
// addresses where several have none.
func (l *HomeList) name() {
	taken := map[string]bool{}
	for _, rec := range l.Homes {
		taken[rec.Name] = true
	}
	for _, home := range slices.Sorted(maps.Keys(l.Homes)) {
		rec := l.Homes[home]
		if rec.Name != "" || rec.Project != "" {
			continue
		}
		rec.Name = "CYFR"
		for n := 2; taken[rec.Name]; n++ {
			rec.Name = fmt.Sprintf("CYFR %d", n)
		}
		taken[rec.Name] = true
		l.Homes[home] = rec
	}
}

// admitted is whether change from a to b is a change of admission: another
// client, or a certificate held where none was, or none where one was. A
// renewal, a new certificate for the same client, is none.
func admitted(a, b ClientRecord) bool {
	return a.ClientID != b.ClientID || (len(a.Certificate) == 0) != (len(b.Certificate) == 0)
}

// Homes keeps a list of CYFRs in a file of its own, private to its owner:
// homes.json beside the key they admit (DeviceDir, or an account's folder in
// AppDir). Only the process holding the shell's listener writes it. A file
// that is not such a list is refused, and never written over; a field of an
// entry this program does not know is dropped at its next write.
type Homes string

// Load reads the list; none is an empty one.
func (f Homes) Load() (HomeList, error) {
	l := HomeList{Version: HomesVersion, Homes: map[string]ClientRecord{}}
	raw, err := os.ReadFile(string(f))
	if errors.Is(err, fs.ErrNotExist) {
		return l, nil
	}
	if err != nil {
		return l, err
	}
	var read HomeList
	if json.Unmarshal(raw, &read) != nil {
		return l, fmt.Errorf("%s is not a list of CYFRs", f)
	}
	if read.Version != HomesVersion {
		return l, fmt.Errorf("%s is a list of CYFRs of version %d, which this program does not read", f, read.Version)
	}
	if read.Homes == nil {
		read.Homes = map[string]ClientRecord{}
	}
	for home, rec := range read.Homes {
		if canonical, ok := account.CanonicalHome(home); !ok || canonical != home || rec.Generation == 0 ||
			rec.Generation > read.Generations || rec.Project != "" && !filepath.IsAbs(rec.Project) || !linked(home, rec) {
			return l, fmt.Errorf("%s holds an entry it cannot read, %q", f, home)
		}
		// A list written before entries carried the mark: an entry that
		// holds a client was let in, and says so from this reading on,
		// whatever clears its client next.
		if rec.ClientID != "" && !rec.Admitted {
			rec.Admitted = true
			read.Homes[home] = rec
		}
	}
	for home, gone := range read.Gone {
		if _, held := read.Homes[home]; held || gone == 0 || gone > read.Generations {
			return l, fmt.Errorf("%s holds an entry it cannot read, %q", f, home)
		}
	}
	if _, ok := read.Homes[read.Last]; read.Last != "" && !ok {
		return l, fmt.Errorf("%s names a last CYFR it does not hold", f)
	}
	read.name()
	return read, nil
}

// linked is whether rec's link and installation key are an entry's at
// home: none of either, or a link alone or an invitation's link whose
// private address is home, with an installation key, on an entry that is
// no folder's.
func linked(home string, rec ClientRecord) bool {
	if rec.Link == "" {
		return rec.InstallKey == ""
	}
	l, err := link.ParseLink(rec.Link)
	_, bad := link.ParseInstallKey(rec.InstallKey)
	return err == nil && bad == nil && (l.Role == link.Reach || l.Role == link.Invite) && rec.Project == "" &&
		l.Public().Address(l.Port) == home
}

// Join is the installation key this computer is let into the CYFR l
// reaches by, at its private address: the one its entry there keeps, or,
// where the list holds none there, a new one kept in a new entry with the
// link, which moves the list's count; the invitation's code the entry
// keeps (code, or ""); and whether the key is new (fresh), which no device
// of that CYFR can have let in yet. A link the
// entry holds is replaced by l, which names the same server and port, so
// a link given anew (its relay region chosen again) is the one kept: an
// invitation's whole, a newer invitation's code replacing one kept, whether
// or not this device is admitted there, since an invitation to a chat
// there is redeemed by a hello under its code (Shell.admission); any other
// alone, keeping a code the entry holds while it is younger than any
// invitation lives (InvitationLife), and dropping it after. A folder's
// entry is refused.
func (f Homes) Join(l link.Link) (key, code string, fresh bool, err error) {
	if l.Role != link.Invite {
		l.Role, l.Secret = link.Reach, ""
	}
	home := l.Public().Address(l.Port)
	var refused error
	err = f.Update(func(list *HomeList) bool {
		rec, held := list.Homes[home]
		switch {
		case held && rec.Project != "":
			refused = fmt.Errorf("this computer lists %s as the CYFR in %s, not as one reached by its link", home, rec.Project)
			return false
		case held && rec.InstallKey != "":
			key = rec.InstallKey
			was, _ := link.ParseLink(rec.Link)
			switch {
			case l.Role == link.Invite && (was.Role != link.Invite || was.Secret != l.Secret):
				rec.Invited = time.Now()
			case l.Role == link.Reach && was.Role == link.Invite && time.Since(rec.Invited) < InvitationLife:
				l.Role, l.Secret = link.Invite, was.Secret
			case l.Role == link.Reach:
				// Kept past any invitation's life, the CYFR never answered for
				// it: it admits nobody now, and goes.
				rec.Invited = time.Time{}
			}
			code = l.Secret
			if rec.Link == l.String() {
				return false
			}
			rec.Link = l.String()
			list.Homes[home] = rec
			return true
		case held:
			refused = fmt.Errorf("this computer lists %s as a CYFR it reaches without a link", home)
			return false
		}
		key, code, fresh = link.NewInstallKey(), l.Secret, true
		rec = ClientRecord{Link: l.String(), InstallKey: key}
		if code != "" {
			rec.Invited = time.Now()
		}
		list.add(home, rec)
		return true
	})
	if err := errors.Join(err, refused); err != nil {
		return "", "", false, err
	}
	return key, code, fresh, nil
}

// spend drops code, an invitation's, from rec's link where that link
// keeps it, and is whether it did: the device's first hello brought it
// and was admitted or refused for good, so nothing brings it again.
func (rec *ClientRecord) spend(code string) bool {
	if code == "" || rec.Link == "" {
		return false
	}
	l, err := link.ParseLink(rec.Link)
	if err != nil || l.Role != link.Invite || l.Secret != code {
		return false
	}
	l.Role, l.Secret = link.Reach, ""
	rec.Link, rec.Invited = l.String(), time.Time{}
	return true
}

// homesLocks holds one lock a list's path: every writer of a list in this
// process takes it, and only the process holding the shell's listener
// writes one.
var homesLocks sync.Map

// Update reads the list, lets change edit it and, when change answers
// true, writes it in one step, all under the list's one lock. A list that
// cannot be read is left as it is.
func (f Homes) Update(change func(*HomeList) bool) error {
	l, _ := homesLocks.LoadOrStore(string(f), &sync.Mutex{})
	mu := l.(*sync.Mutex)
	mu.Lock()
	defer mu.Unlock()
	list, err := f.Load()
	if err != nil {
		return err
	}
	if !change(&list) {
		return nil
	}
	list.name()
	return writeJSON(string(f), list)
}

// add puts rec in the list at home as a new entry, moving the count.
func (l *HomeList) add(home string, rec ClientRecord) ClientRecord {
	l.Generations++
	rec.Generation, rec.Admitted = l.Generations, rec.Admitted || rec.ClientID != ""
	l.Homes[home] = rec
	delete(l.Gone, home)
	return rec
}

// Selection is a CYFR of the list, by its address, being selected: it reads
// as that CYFR's entry, with the client and certificate the entry holds.
// Until the selection is committed (the app opened it) or the CYFR admits
// this device, an entry the list does not hold yet is not added, and every
// change the shell makes (a refused first hello's forget among them) stays
// in memory. Once bound to an entry it writes that entry alone, and only
// while the list holds that same one.
type Selection struct {
	file Homes
	home string
	mu   sync.Mutex
	rec  ClientRecord
	// bound is the list's count for home as the selection read it, or as
	// its own last write left it: it writes only while that is so.
	bound uint64
}

// Row is how a selection began: from an entry of the list a person
// pressed, as the list held it then (its count, from Row), or from an
// address a person typed (Typed). A selection begun from a row is bound to
// that entry from the press on, so its every write, the commit's and an
// admission's, is refused once the list no longer holds that same entry,
// whatever ended it meanwhile: it updates its row and never adds one. Only
// a selection begun from an address adds an entry.
type Row uint64

// Typed is the beginning of a selection of an address a person typed.
const Typed Row = 0

// Row is the entry at home as a person pressed it, and its record as the
// same reading holds it: refused where the list holds none there.
func (f Homes) Row(home string) (Row, ClientRecord, error) {
	l, err := f.Load()
	if err != nil {
		return Typed, ClientRecord{}, err
	}
	rec, held := l.Homes[home]
	if !held {
		return Typed, ClientRecord{}, errUnkept
	}
	return Row(rec.Generation), rec, nil
}

// errUnkept refuses a selection begun from a row the list holds no more.
var errUnkept = errors.New("this computer no longer keeps it")

// IsUnkept is whether err refused a row the list holds no more.
func IsUnkept(err error) bool { return errors.Is(err, errUnkept) }

// begin is the count a selection begun from from, at home in l, is bound
// to: the row's own, refused where the list's entry there is another now.
func (l *HomeList) begin(home string, from Row) (uint64, error) {
	at := l.at(home)
	if from != Typed && at != uint64(from) {
		return 0, errUnkept
	}
	return at, nil
}

// Select begins selecting home, a remote CYFR's origin, from a row or
// an address typed (Row); it writes nothing. An address the list holds as
// a folder's CYFR is refused: a folder's entry never becomes one
// elsewhere.
func (f Homes) Select(home string, from Row) (*Selection, error) {
	rec, bound, err := f.selecting(home, from)
	if err != nil {
		return nil, err
	}
	if rec.Project != "" {
		return nil, fmt.Errorf("this computer lists %s as the CYFR in %s, not as one elsewhere", home, rec.Project)
	}
	return &Selection{file: f, home: home, rec: rec, bound: bound}, nil
}

// SelectLocal begins selecting the CYFR at home set up in project, a local
// project's absolute directory, from a row or an address (Row); it writes
// nothing. An address the list holds as a CYFR elsewhere, or as another
// folder's, is refused. id is that CYFR's own (ClientRecord.Home): where the
// folder's entry is of another, one that is there no more, the selection
// begins as one the list does not hold, with no client of that other's, and
// its entry takes the other's place once it is written.
func (f Homes) SelectLocal(home, project, id string, from Row) (*Selection, error) {
	rec, bound, err := f.selecting(home, from)
	if err != nil {
		return nil, err
	}
	switch {
	case rec.Generation != 0 && rec.Project == "":
		return nil, fmt.Errorf("this computer lists %s as a CYFR elsewhere, not as the one in %s", home, project)
	case rec.Generation != 0 && rec.Project != project:
		return nil, fmt.Errorf("this computer lists %s as the CYFR in %s, not as the one in %s", home, rec.Project, project)
	}
	if rec.Home != id {
		rec = ClientRecord{Generation: rec.Generation, Home: id}
	}
	rec.Project = project
	return &Selection{file: f, home: home, rec: rec, bound: bound}, nil
}

// selecting is home's entry, its zero value where the list holds none, and
// the count its selection from from is bound to.
func (f Homes) selecting(home string, from Row) (ClientRecord, uint64, error) {
	l, err := f.Load()
	if err != nil {
		return ClientRecord{}, 0, err
	}
	bound, err := l.begin(home, from)
	return l.Homes[home], bound, err
}

// Entry is the selection of whatever the list holds at home, as it holds
// it: a shell given no ClientStore keeps its standing there.
func (f Homes) Entry(home string) (*Selection, error) {
	l, err := f.Load()
	if err != nil {
		return nil, err
	}
	return &Selection{file: f, home: home, rec: l.Homes[home], bound: l.at(home)}, nil
}

// Load is the selected CYFR's record.
func (s *Selection) Load() (ClientRecord, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.rec, nil
}

// entry is the selected CYFR's own entry in l, if l holds one: an entry of
// another CYFR that was at its address before is none of its.
func (s *Selection) entry(l *HomeList) (rec ClientRecord, held bool) {
	rec, held = l.Homes[s.home]
	return rec, held && rec.Home == s.rec.Home
}

// Update applies change to the selected CYFR's record, and to its entry
// while nothing about its address changed since the selection read it or
// last wrote it (bound): to the entry the list holds, or, where it holds
// none and the change is an admission (a client and the certificate this
// CYFR issued it), as the entry it adds. An admission moves the list's
// count, and the selection is bound to its own write once that write is
// on disk: a write that failed leaves it bound as it was, so a retry
// writes.
func (s *Selection) Update(change func(*ClientRecord) bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	change(&s.rec)
	var written *ClientRecord
	err := s.file.Update(func(l *HomeList) bool {
		if l.at(s.home) != s.bound {
			return false
		}
		cur, held := s.entry(l)
		switch {
		case held:
			before := cur
			if !change(&cur) {
				return false
			}
			cur.Generation, cur.Admitted = before.Generation, before.Admitted || cur.ClientID != ""
			if admitted(before, cur) {
				l.Generations++
				cur.Generation = l.Generations
			}
			l.Homes[s.home] = cur
			written = &cur
			return true
		case s.rec.ClientID != "" && len(s.rec.Certificate) != 0:
			added := l.add(s.home, s.rec)
			written = &added
			return true
		}
		return false
	})
	if err == nil && written != nil {
		s.bind(*written)
	}
	return err
}

// Unlist takes the selected CYFR's entry off the list, decided in the
// write's hold: only while still answers true there, the list holds the
// entry the selection is bound to, and that CYFR never let this device in
// under it (Admitted). A folder's entry stays.
func (s *Selection) Unlist(still func() bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.file.Update(func(l *HomeList) bool {
		cur, held := l.Homes[s.home]
		if !held || l.at(s.home) != s.bound || cur.Admitted || cur.ClientID != "" || cur.Project != "" || !still() {
			return false
		}
		l.remove(s.home)
		return true
	})
}

// bind binds the selection to its entry as its own write left it on disk.
func (s *Selection) bind(written ClientRecord) {
	s.bound, s.rec.Generation = written.Generation, written.Generation
}

// Commit writes the selection once the app opened it: its entry is added
// where the list holds none at its address, or kept, and it is the CYFR
// selected last. An address whose entry came, went or was admitted anew
// since the selection read it refuses it.
func (s *Selection) Commit() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	var refused error
	var added *ClientRecord
	err := s.file.Update(func(l *HomeList) bool {
		if l.at(s.home) != s.bound {
			refused = fmt.Errorf("this computer's list changed at %s meanwhile", s.home)
			return false
		}
		if _, held := s.entry(l); !held {
			cur := l.add(s.home, s.rec)
			added = &cur
		}
		l.Last = s.home
		return true
	})
	if err == nil && added != nil {
		s.bind(*added)
	}
	return errors.Join(err, refused)
}

// Name calls the CYFR at home name on this computer, in the entry the list
// holds there; "" gives it the name a CYFR added now would get, and a
// folder's its folder's.
func (f Homes) Name(home, name string) error {
	return f.Update(func(l *HomeList) bool {
		rec, held := l.Homes[home]
		if !held || rec.Name == name {
			return false
		}
		rec.Name = name
		l.Homes[home] = rec
		return true
	})
}

// Forget removes the entry at home.
func (f Homes) Forget(home string) error {
	return f.Update(func(l *HomeList) bool {
		_, held := l.Homes[home]
		l.remove(home)
		return held
	})
}

// Readmit drops each entry's client and certificate, which an account's key
// before this one was admitted under; the CYFRs, their links and their
// installation keys stay.
func (f Homes) Readmit() error {
	return f.Update(func(l *HomeList) bool {
		for home, rec := range l.Homes {
			l.Generations++
			rec.ClientID, rec.Certificate, rec.Generation = "", nil, l.Generations
			l.Homes[home] = rec
		}
		return len(l.Homes) > 0
	})
}
