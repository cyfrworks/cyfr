// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"context"
	"encoding/json"
	"fmt"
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

// A CYFR its shell took off the list while it opened nothing, as a code
// refused for good takes one that never let this device in
// (shell.ClientStore.Unlist), is gone from every rail at once: a read that
// waits for the list's next change is answered without it.
func TestACYFRItsShellTookOffTheListGoesFromEveryRail(t *testing.T) {
	refused := &refusal.Error{Class: "forbidden", Message: "This invitation can no longer be used. Ask whoever invited you for a new one."}
	la := newLinkedApp(t, t.TempDir())
	text, l := linkVector(t, "invite")
	home := l.Public().Address(l.Port)
	la.in.Store(true)
	// The shell's hello refused for good: its entry goes from the list as
	// the shell's Unlist takes it.
	openAt = func(*shell.Shell, context.Context) (string, error) {
		_ = la.homes().Forget(home)
		return "", refused
	}
	waiting := make(chan railList, 1)
	done := la.connect(t, "/bootstrap/connect", paste(text))
	if m := la.next(t); m.Type != TypeHome {
		t.Fatalf("main heard %+v", m)
	}
	shown := la.rail(t, 0)
	if len(shown.CYFRs) != 1 {
		t.Fatalf("the rail shows %+v while it opens", shown)
	}
	go func() { waiting <- la.rail(t, shown.Seq) }()
	la.ready(home)
	if got := answered(t, done); got.Error != refused.Message || got.Join != nil || got.Next != "" {
		t.Fatalf("the invitation answered %+v", got)
	}
	select {
	case next := <-waiting:
		if len(next.CYFRs) != 0 {
			t.Fatalf("the rail shows %+v", next)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no rail heard that the CYFR went")
	}
}

// askHeld is a tunnel whose asks wait until release, then answer the
// press's cancellation, as an ask a sign-out ended answers it.
type askHeld struct {
	*tunnelTo
	asking  chan struct{}
	release chan struct{}
}

func (f *askHeld) Ask(ctx context.Context) error {
	f.asking <- struct{}{}
	<-f.release
	return context.Canceled
}

// What a Connect does to the list it does for the account it was pressed
// under, and only where the CYFR answered: an invitation's press that a
// sign-out cancelled while it asked leaves the list of the account signed in
// since as it was, its own entry at the same CYFR included.
func TestAConnectCancelledBySignOutChangesNoOtherAccountsList(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	plain, l := linkVector(t, "")
	home := l.Public().Address(l.Port)
	_, il := linkVector(t, "invite")
	invite := l
	invite.Role, invite.Secret = link.Invite, il.Secret

	la.SignOut()
	la.next(t)
	la.signsInAs(t, "bob")
	if got := la.post(t, "/bootstrap/connect", paste(plain)); got.Join == nil {
		t.Fatalf("bob's link answered %+v", got)
	}
	bobs := la.homes()
	la.SignOut()
	la.next(t)
	la.signsInAs(t, "ada")

	held := &askHeld{asking: make(chan struct{}), release: make(chan struct{})}
	tunnelOf := la.Tunnel
	la.Tunnel = func(l link.Link, key string) (Tunnel, error) {
		f, err := tunnelOf(l, key)
		held.tunnelTo = f.(*tunnelTo)
		return held, err
	}
	done := la.connect(t, "/bootstrap/connect", paste(invite.String()))
	<-held.asking
	la.SignOut()
	la.next(t)
	la.signsInAs(t, "bob")
	close(held.release)
	if got := answered(t, done); got.Next != "" || got.Join != nil {
		t.Fatalf("the cancelled press answered %+v", got)
	}
	list, err := bobs.Load()
	if _, held := list.Homes[home]; err != nil || !held || la.homes() != bobs {
		t.Fatalf("bob's list holds %v at %s (%v)", held, home, err)
	}
}

// A CYFR reached by its link that let this computer in before says the one
// sentence, its request under it, whatever keeps it shut: its pages not
// answering though its link lets this computer through, or its hello
// refused, a code kept from an earlier paste refused with it. Only a press
// that brought an invitation is told what came of that invitation.
func TestACYFRThatLetThisComputerInBeforeSaysTheOneSentenceWhateverKeepsItShut(t *testing.T) {
	refused := &refusal.Error{Class: "not_found", Message: "This invitation can no longer be used. Ask whoever invited you for a new one."}
	for name, shut := range map[string]func(la *linkedApp){
		"its pages do not answer": func(la *linkedApp) {
			la.Discover = func(context.Context, *http.Client, string) (account.Discovered, error) {
				return account.Discovered{}, account.ErrUnreachable
			}
		},
		"its hello is refused": func(la *linkedApp) {
			openAt = func(*shell.Shell, context.Context) (string, error) { return "", refused }
		},
	} {
		t.Run(name, func(t *testing.T) {
			la := newLinkedApp(t, t.TempDir())
			home, _ := la.openLinked(t)
			// Let in, as the shell's admission writes it.
			if err := la.homes().Update(func(l *shell.HomeList) bool {
				rec := l.Homes[home]
				rec.ClientID = "pcl_1"
				l.Homes[home] = rec
				return true
			}); err != nil {
				t.Fatal(err)
			}
			la.sh.Lock("CYFR stopped answering.")
			la.next(t)
			shut(la)
			pressed := la.connect(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"})
			if name == "its hello is refused" {
				if m := la.next(t); m.Type != TypeHome {
					t.Fatalf("main heard %+v", m)
				}
				la.ready(home)
			}
			if got := answered(t, pressed); got.Error != "" || got.Join == nil || !got.Join.Before {
				t.Fatalf("the row answered %+v", got)
			}
			if name != "its hello is refused" {
				return
			}
			list, _ := la.homes().Load()
			l, _ := link.ParseLink(list.Homes[home].Link)
			_, il := linkVector(t, "invite")
			l.Role, l.Secret = link.Invite, il.Secret
			brought := la.connect(t, "/bootstrap/connect", paste(l.String()))
			if m := la.next(t); m.Type != TypeHome {
				t.Fatalf("main heard %+v", m)
			}
			la.ready(home)
			if got := answered(t, brought); got.Error != refused.Message || got.Join != nil {
				t.Fatalf("the invitation answered %+v", got)
			}
		})
	}
}

// A CYFR that refused this computer at its door is asked nothing more by
// itself: the request's page asks again only where the CYFR said nothing,
// so it takes none of that CYFR's joining places, sockets or requests, and
// a press is what asks it again.
func TestACYFRThatRefusedThisComputerIsAskedNothingMoreByItself(t *testing.T) {
	refused := &refusal.Error{Class: "forbidden", Message: "This CYFR has not let you in. Whoever runs it can let you in."}
	la := newLinkedApp(t, t.TempDir())
	home, _ := la.openLinked(t)
	if err := la.homes().Update(func(l *shell.HomeList) bool {
		rec := l.Homes[home]
		rec.ClientID = "pcl_1"
		l.Homes[home] = rec
		return true
	}); err != nil {
		t.Fatal(err)
	}
	la.sh.Lock("CYFR stopped answering.")
	la.next(t)
	hellos := 0
	openAt = func(*shell.Shell, context.Context) (string, error) { hellos++; return "", refused }
	kept := map[string]string{"address": home, "kept": "true"}
	pressed := la.connect(t, "/bootstrap/connect", kept)
	if m := la.next(t); m.Type != TypeHome {
		t.Fatalf("main heard %+v", m)
	}
	la.ready(home)
	if got := answered(t, pressed); got.Join == nil || !got.Join.Before || !got.Join.Refused {
		t.Fatalf("the row answered %+v", got)
	}
	la.mu.Lock()
	asked := len(la.hosts)
	la.mu.Unlock()
	for range 3 {
		page := la.connect(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true", "again": "true"})
		select {
		case m := <-la.sent:
			la.ready(home)
			answered(t, page)
			t.Fatalf("the request's page asked the CYFR again by itself: main heard %+v", m)
		case got := <-page:
			if got.Join == nil || !got.Join.Before || !got.Join.Refused || got.Error != "" {
				t.Fatalf("the request's page answered %+v", got)
			}
		}
	}
	la.mu.Lock()
	if len(la.hosts) != asked || hellos != 1 {
		la.mu.Unlock()
		t.Fatalf("by itself the app asked the CYFR %d times more, said hello %d times", len(la.hosts)-asked, hellos)
	}
	la.mu.Unlock()

	// Let in again, the person's own Connect of an invitation opens it at
	// once: nothing the page held back stands in its way.
	openAt = func(*shell.Shell, context.Context) (string, error) { return ticketed, nil }
	list, _ := la.homes().Load()
	l, _ := link.ParseLink(list.Homes[home].Link)
	_, il := linkVector(t, "invite")
	l.Role, l.Secret = link.Invite, il.Secret
	brought := la.connect(t, "/bootstrap/connect", paste(l.String()))
	if m := la.next(t); m.Type != TypeHome {
		t.Fatalf("main heard %+v", m)
	}
	la.ready(home)
	if got := answered(t, brought); got.Next != "/" {
		t.Fatalf("the invitation answered %+v", got)
	}
}

// notListed is the shell's error for a first hello the door of a CYFR
// reached by its link refused, this computer never let in there
// (shell.ErrNotOnDeviceList), in the CYFR's words for a person there on a
// new computer (Prima.Refusal's link_refused).
func notListed() error {
	return fmt.Errorf("%w (%w)", shell.ErrNotOnDeviceList, &refusal.Error{Class: "forbidden",
		Message: "This installation of the CYFR app is not on this CYFR's device list. A device already in can allow it under Devices, or a person on this CYFR's own machine."})
}

// A computer never let in waits on its request's page at no cost to the
// CYFR's bounds: the page's own asks, forty of them, two minutes', are the
// link's own ask alone while that CYFR's link lets it through nowhere, the
// request staying shown. Where an invitation open lets it through, the
// first of them goes on to the CYFR's discovery and a hello once, and its
// refusal leaves the request shown, saying that a press opens it once a
// device allows it: the page asks nothing more by itself.
func TestAComputerWaitingToBeLetInAsksNoMoreThanItsLinkAllows(t *testing.T) {
	for name, through := range map[string]bool{"nothing open": false, "an invitation open": true} {
		t.Run(name, func(t *testing.T) {
			la := newLinkedApp(t, t.TempDir())
			text, l := linkVector(t, "")
			home := l.Public().Address(l.Port)
			first := la.post(t, "/bootstrap/connect", paste(text))
			if first.Join == nil {
				t.Fatalf("the link answered %+v", first)
			}
			la.in.Store(through)
			hellos := 0
			openAt = func(*shell.Shell, context.Context) (string, error) { hellos++; return "", notListed() }
			var last answer
			for range 40 {
				page := la.connect(t, "/bootstrap/connect", map[string]string{"address": text, "again": "true"})
				select {
				case m := <-la.sent:
					if m.Type != TypeHome {
						t.Fatalf("main heard %+v", m)
					}
					la.ready(home)
					last = answered(t, page)
				case last = <-page:
				}
				if last.Join == nil || last.Join.Request != first.Join.Request || last.Error != "" {
					t.Fatalf("the page was answered %+v", last)
				}
			}
			la.mu.Lock()
			discovered := len(la.hosts)
			la.mu.Unlock()
			want := 0
			if through {
				want = 1
			}
			if discovered != want || hellos != want || last.Join.Refused != through {
				t.Fatalf("after 40 asks: %d discoveries and %d hellos, the page %+v", discovered, hellos, last.Join)
			}
		})
	}
}

// A computer of somebody already in, not on the device list yet, can be
// let in under Devices while an invitation is open, as when none is: its
// link lets it through to the CYFR, whose door refuses its hello as one not
// on the device list, and the app shows this computer's request, saying
// that a press opens the CYFR once a device allows it. Allowed, one press
// opens it.
func TestAComputerNotOnTheDeviceListYetIsShownItsRequestWhileItsLinkLetsItThrough(t *testing.T) {
	la := newLinkedApp(t, t.TempDir())
	text, l := linkVector(t, "")
	home := l.Public().Address(l.Port)
	la.in.Store(true)
	openAt = func(*shell.Shell, context.Context) (string, error) { return "", notListed() }
	for _, body := range []map[string]string{paste(text), {"address": home, "kept": "true"}} {
		page := la.connect(t, "/bootstrap/connect", body)
		var got answer
		select {
		case m := <-la.sent:
			if m.Type != TypeHome {
				t.Fatalf("main heard %+v", m)
			}
			la.ready(home)
			got = answered(t, page)
		case got = <-page:
		}
		if got.Error != "" || got.Join == nil || got.Join.Before || (body["kept"] != "" && !got.Join.Refused) {
			t.Fatalf("%v answered %+v", body, got)
		}
	}

	// Allowed under Devices: one press opens it.
	openAt = func(*shell.Shell, context.Context) (string, error) { return ticketed, nil }
	pressed := la.connect(t, "/bootstrap/connect", map[string]string{"address": home, "kept": "true"})
	if m := la.next(t); m.Type != TypeHome {
		t.Fatalf("main heard %+v", m)
	}
	la.ready(home)
	if got := answered(t, pressed); got.Next != "/" {
		t.Fatalf("the press answered %+v", got)
	}
}
