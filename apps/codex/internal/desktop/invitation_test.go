// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/refusal"
	"github.com/cyfr/codex/internal/shell"
)

// invitationVector is the invitation at a CYFR's browser address that
// tests/fixtures/invitation_qr.json holds, as the CYFR's page draws it
// (Sanctum.Invitations' browser link): its text, that CYFR's address and
// the code.
func invitationVector(t *testing.T) (text, home, code string) {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "invitation_qr.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		Codes []struct {
			Link string `json:"link"`
		} `json:"codes"`
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	for _, c := range v.Codes {
		if strings.HasPrefix(c.Link, "https://") {
			origin, code, _, ok := link.InvitationAt(c.Link)
			home, canon := account.CanonicalHome(origin)
			if !ok || !canon {
				t.Fatalf("the invitation %q does not read as one", c.Link)
			}
			return c.Link, home, code
		}
	}
	t.Fatal("invitation_qr.json holds no invitation at a browser address")
	return "", "", ""
}

// asking records every address the app asks for a CYFR's sign-in page.
func (a *app) asking() func() []string {
	var mu sync.Mutex
	var asked []string
	discover := a.Discover
	a.Discover = func(ctx context.Context, c *http.Client, home string) (account.Discovered, error) {
		mu.Lock()
		asked = append(asked, home)
		mu.Unlock()
		return discover(ctx, c, home)
	}
	return func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), asked...)
	}
}

// An invitation at a CYFR's browser address, pasted, typed or read from a
// code, connects to that CYFR at that address, its code brought by the
// device's first hello there and by nothing else: the sign-in page is asked
// at the address alone, main hears the address alone, and the list keeps
// nothing of the code.
func TestAnInvitationAtACYFRsAddressGoesWithItsFirstHelloAlone(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	text, home, code := invitationVector(t)
	asked := a.asking()
	_, invitation := a.broughtBy()
	done := a.connect(t, "/bootstrap/connect", paste("  "+text+"\n"))
	m := a.next(t)
	if m.Type != TypeHome || m.Home != home || *invitation != code || !reflect.DeepEqual(asked(), []string{home}) {
		t.Fatalf("main heard %+v, the first hello brings %q, the sign-in page was asked at %v", m, *invitation, asked())
	}
	a.ready(home)
	if got := answered(t, done); got.Next != "/" {
		t.Fatalf("Connect answered %+v", got)
	}
	a.opened(t, home)
	raw, err := os.ReadFile(string(a.homes()))
	if err != nil || strings.Contains(string(raw), code) {
		t.Fatalf("the list keeps the code: %s (%v)", raw, err)
	}
}

// An invitation not whole, or at an http address this app reaches by no
// link (one only its CYFR's own computer opens), is refused in a sentence
// that says so, and nothing is asked of anybody.
func TestAnInvitationAtAnAddressTheAppCannotUseIsRefusedAndSentNowhere(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	_, home, code := invitationVector(t)
	asked := a.asking()
	for text, said := range map[string]string{
		home + "/invite#" + code[:20]:                             "That invitation is not whole. Copy it again, whole, or ask whoever invited you to send it again.",
		"http://h-aaaaaaaaaaaaaaaa.localhost:4000/invite#" + code: notHereInvitation,
		"http://cyfr.example/invite#" + code:                      notHereInvitation,
	} {
		if got := a.post(t, "/bootstrap/connect", paste(text)); got.Error != said || got.Next != "" {
			t.Fatalf("%s answered %+v", text, got)
		}
	}
	if len(asked()) != 0 {
		t.Fatalf("the app asked %v", asked())
	}
	a.quiet(t)
}

// An invitation at the private address of a CYFR this computer reaches by
// its link goes through that link, as the invitation's own link would: the
// code is kept with that CYFR's entry until its first hello there, which
// brings it.
func TestAnInvitationAtTheAddressOfACYFRReachedByItsLinkGoesThroughTheLink(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	plain, l := linkVector(t, "")
	_, il := linkVector(t, "invite")
	home := l.Public().Address(l.Port)
	if got := la.post(t, "/bootstrap/connect", paste(plain)); got.Join == nil {
		t.Fatalf("the plain link answered %+v", got)
	}
	la.in.Store(true)
	_, invitation := la.broughtBy()
	done := la.connect(t, "/bootstrap/connect", paste(home+"/invite#"+il.Secret))
	if m := la.next(t); m.Type != TypeHome || m.Home != home || *invitation != il.Secret {
		t.Fatalf("main heard %+v, the first hello brings %q", m, *invitation)
	}
	la.ready(home)
	if got := answered(t, done); got.Next != "/" {
		t.Fatalf("Connect answered %+v", got)
	}
	list, err := la.homes().Load()
	kept, _ := link.ParseLink(list.Homes[home].Link)
	if err != nil || kept.Role != link.Invite || kept.Secret != il.Secret || kept.Public().Address(kept.Port) != home {
		t.Fatalf("the list keeps %+v", list.Homes[home])
	}
}

// A CYFR reached by its link that let this computer in before and does not
// now answers every press the same way: the request, marked as one that let
// this computer in before (the page's one sentence), at the row, at Connect
// by its address and asked again, whatever code an earlier paste left kept.
// Only a press that brought an invitation is told the invitation's sentence.
func TestACYFRThatDoesNotOpenNowAnswersEveryPressAlikeWhateverCodeIsKept(t *testing.T) {
	dir := t.TempDir()
	la := newLinkedApp(t, dir)
	home, _ := la.openLinked(t)
	if err := la.homes().Update(func(l *shell.HomeList) bool {
		rec := l.Homes[home]
		rec.ClientID = "pcl_1"
		l.Homes[home] = rec
		return true
	}); err != nil {
		t.Fatal(err)
	}
	la.in.Store(false)
	la.sh.Lock("CYFR stopped answering.")
	la.next(t)

	// An old invitation to that CYFR pasted: this press brought one, and is
	// told so.
	_, il := linkVector(t, "invite")
	list, err := la.homes().Load()
	l, _ := link.ParseLink(list.Homes[home].Link)
	if err != nil {
		t.Fatal(err)
	}
	l.Role, l.Secret = link.Invite, il.Secret
	if got := la.post(t, "/bootstrap/connect", paste(l.String())); got.Error != InvitationRefused || got.Join != nil {
		t.Fatalf("the old invitation answered %+v", got)
	}
	// Every other press, in this run and the next, shows the request.
	again := newLinkedApp(t, dir)
	for _, app := range []*linkedApp{la, again} {
		for _, body := range []map[string]string{
			{"address": home, "kept": "true"},
			{"address": home},
			{"address": home, "kept": "true", "again": "true"},
		} {
			if got := app.post(t, "/bootstrap/connect", body); got.Error != "" || got.Join == nil || !got.Join.Before {
				t.Fatalf("%v answered %+v", body, got)
			}
		}
	}
}

// A code kept with a CYFR's entry goes once it is older than any invitation
// lives: the CYFR never answered for it, and it admits nobody now. A
// younger one stays, for the first hello that reaches that CYFR.
func TestACodeKeptPastAnInvitationsLifeGoes(t *testing.T) {
	dir := t.TempDir()
	la := newLinkedApp(t, dir)
	invite, l := linkVector(t, "invite")
	home := l.Public().Address(l.Port)
	if got := la.post(t, "/bootstrap/connect", paste(invite)); got.Error != InvitationRefused {
		t.Fatalf("the invitation answered %+v", got)
	}
	list, err := la.homes().Load()
	if err != nil || list.Homes[home].Link != invite || time.Since(list.Homes[home].Invited) > time.Minute {
		t.Fatalf("the list keeps %+v", list.Homes[home])
	}
	if err := la.homes().Update(func(l *shell.HomeList) bool {
		rec := l.Homes[home]
		rec.Invited = time.Now().Add(-shell.InvitationLife - time.Minute)
		l.Homes[home] = rec
		return true
	}); err != nil {
		t.Fatal(err)
	}
	again := newLinkedApp(t, dir)
	again.in.Store(true)
	_, invitation := again.broughtBy()
	done := again.connect(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"})
	if m := again.next(t); m.Type != TypeHome || *invitation != "" {
		t.Fatalf("main heard %+v, the first hello brings %q", m, *invitation)
	}
	again.ready(home)
	answered(t, done)
	list, _ = again.homes().Load()
	plain := l
	plain.Role, plain.Secret = link.Reach, ""
	if rec := list.Homes[home]; rec.Link != plain.String() || !rec.Invited.IsZero() {
		t.Fatalf("the list keeps %+v", rec)
	}
}

// A CYFR whose hello refuses the invitation a press brought, for good, the
// code dropped, is taken off the list that press put it on where it never
// let this computer in: its row would refuse every press. One that let this
// computer in once stays, with its menu, and so does one whose code waits
// for a later press.
func TestARefusedInvitationListsNoCYFRItNeverLetIn(t *testing.T) {
	refused := &refusal.Error{Class: "forbidden", Message: "This invitation can no longer be used. Ask whoever invited you for a new one."}
	for name, c := range map[string]struct{ before, drops, listed bool }{
		"never let in, refused for good": {before: false, drops: true, listed: false},
		"let in once, refused for good":  {before: true, drops: true, listed: true},
		"never let in, kept for later":   {before: false, drops: false, listed: true},
	} {
		t.Run(name, func(t *testing.T) {
			la := newLinkedApp(t, t.TempDir())
			text, l := linkVector(t, "invite")
			home := l.Public().Address(l.Port)
			if c.before {
				reach := l
				reach.Role, reach.Secret = link.Reach, ""
				if _, _, _, err := la.homes().Join(reach); err != nil {
					t.Fatal(err)
				}
				if err := la.homes().Update(func(hl *shell.HomeList) bool {
					rec := hl.Homes[home]
					rec.ClientID = "pcl_1"
					hl.Homes[home] = rec
					return true
				}); err != nil {
					t.Fatal(err)
				}
			}
			la.in.Store(true)
			// The shell's hello refused: a refusal for good drops the code
			// from the entry, as the shell's admission does.
			openAt = func(*shell.Shell, context.Context) (string, error) {
				if c.drops {
					_ = la.homes().Update(func(hl *shell.HomeList) bool {
						rec := hl.Homes[home]
						kept, _ := link.ParseLink(rec.Link)
						kept.Role, kept.Secret = link.Reach, ""
						rec.Link = kept.String()
						hl.Homes[home] = rec
						return true
					})
				}
				return "", refused
			}
			done := la.connect(t, "/bootstrap/connect", paste(text))
			if m := la.next(t); m.Type != TypeHome {
				t.Fatalf("main heard %+v", m)
			}
			la.ready(home)
			if got := answered(t, done); got.Error != refused.Message || got.Join != nil || got.Next != "" {
				t.Fatalf("the invitation answered %+v", got)
			}
			list, err := la.homes().Load()
			if _, held := list.Homes[home]; err != nil || held != c.listed {
				t.Fatalf("listed %v, want %v (%v)", held, c.listed, err)
			}
		})
	}
}
