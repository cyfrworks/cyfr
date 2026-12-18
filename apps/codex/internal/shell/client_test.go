// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/disk"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/refusal"
)

// enrollNow and savedNow reach the shell's enrollment and its saved
// recovery code as the page does once the page's proof is checked
// (enrollByPage, asPage), with a key held since a setup allowed to open.
func enrollNow(s *Shell, ctx context.Context, name string, wait time.Duration) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	s.enroll(ctx, name, wait, true)
}

func savedNow(s *Shell, ctx context.Context, accepted string) {
	ctx, give, ok := s.take(ctx)
	if !ok {
		return
	}
	defer give()
	s.saved(ctx, accepted)
}

// memoryClients keeps a ClientRecord in memory, as a context does.
type memoryClients struct {
	mu sync.Mutex
	c  ClientRecord
	// unlisted is that the record went from its list (Unlist).
	unlisted bool
}

func (m *memoryClients) Load() (ClientRecord, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.c, nil
}
func (m *memoryClients) Update(change func(*ClientRecord) bool) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	change(&m.c)
	return nil
}
func (m *memoryClients) Unlist(still func() bool) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if !m.c.Admitted && m.c.ClientID == "" && still() {
		m.unlisted = true
	}
	return nil
}

// eventually is m's record once ok holds of it, within a second: a
// renewed certificate is kept on a goroutine of its own.
func (m *memoryClients) eventually(ok func(ClientRecord) bool) ClientRecord {
	deadline := time.Now().Add(time.Second)
	for {
		c, _ := m.Load()
		if ok(c) || time.Now().After(deadline) {
			return c
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// device is a device's shell driven from a test, its key in dir and its
// client at this CYFR in clients.
func device(t *testing.T, home *fakeHome, dir string, clients *memoryClients, setup string) *Shell {
	t.Helper()
	return invitedDevice(t, home, dir, clients, setup, "")
}

// invitedDevice is device given an invitation's code as well.
func invitedDevice(t *testing.T, home *fakeHome, dir string, clients ClientStore, setup, invitation string) *Shell {
	t.Helper()
	sh, err := New(Config{
		Address: home.address(), Client: home.srv.Client(), Record: filepath.Join(dir, "key.json"), DataDir: dir,
		Clients: clients, Directory: home.accounts.URL(),
		Detect:     func(string) disk.Report { return disk.Report{Root: disk.Unknown, Data: disk.Unknown} },
		Chip:       func() bool { return false },
		SetupToken: func(context.Context) (string, http.RoundTripper) { return setup, nil },
		Invitation: invitation,
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { sh.Lock("") })
	return sh
}

func newSecret(t *testing.T, sh *Shell) []byte {
	t.Helper()
	p := sh.View().Passphrase
	if p == "" {
		t.Fatal("no passphrase shown for a machine without a chip")
	}
	return []byte(p)
}

// enrolled makes a device's key, has the account mira's device
// approve it, and unlocks it: its first hello, which the door admits as a
// member's. It answers the passphrase.
func enrolled(t *testing.T, home *fakeHome, sh *Shell) []byte {
	t.Helper()
	p := keyed(t, home, sh)
	sh.Unlock(t.Context(), []byte(string(p)))
	if !sh.Unlocked() {
		t.Fatalf("the enrolled command line did not unlock: %s", sh.View().Notice)
	}
	return p
}

// keyed is enrolled up to its unlock: the key made and approved, the
// device locked. It answers the passphrase.
func keyed(t *testing.T, home *fakeHome, sh *Shell) []byte {
	t.Helper()
	identifier, dev, _ := home.account(t, "mira")
	home.mu.Lock()
	home.members[identifier] = true
	home.mu.Unlock()
	p := newSecret(t, sh)
	sh.Make([]byte(string(p)), []byte(string(p)))
	v := sh.View()
	if v.Page != PageEnroll {
		t.Fatalf("a new key shows page %s", v.Page)
	}
	key, _ := account.UnB64(v.Key, 32, 32)
	home.approve(t, identifier, dev, key)
	enrollNow(sh, t.Context(), "mira", time.Second)
	if v := sh.View(); v.Page != PageLocked {
		t.Fatalf("an approved key shows page %s: %s", v.Page, v.Notice)
	}
	return p
}

// A command line added to an existing account: its key is made and
// written before anything is shown, its code and the account page that
// adds it are the key's, the wait for the account's log reads it until a
// device of the person's approves it, and the first unlock says hello
// with no capability, which the door decides; the client is kept and the
// next unlock connects under its certificate, saying no hello.
func TestEnroll_WaitsForTheApprovalThenSaysHello(t *testing.T) {
	old := pollEvery
	pollEvery = 10 * time.Millisecond
	t.Cleanup(func() { pollEvery = old })
	home := newFakeHome(t)
	identifier, dev, _ := home.account(t, "mira")
	home.mu.Lock()
	home.members[identifier] = true
	home.mu.Unlock()
	dir := t.TempDir()
	clients := &memoryClients{}
	sh := device(t, home, dir, clients, "")
	p := newSecret(t, sh)
	sh.Make([]byte(string(p)), []byte(string(p)))
	rec, err := holder.Load(filepath.Join(dir, "key.json"))
	if err != nil || rec.Identifier != "" {
		t.Fatalf("the key record: %+v %v", rec, err)
	}
	v := sh.View()
	kid := account.Kid(rec.PublicKey)
	if v.Page != PageEnroll || v.Code != kid[7:23] || v.Key != b64(rec.PublicKey) ||
		v.AddURL != home.accounts.URL()+"/account/add#key="+b64(rec.PublicKey)+"&alg=ed25519&kind=device&code="+kid[7:23] {
		t.Fatalf("the enroll page: %+v", v)
	}

	enrollNow(sh, t.Context(), "nobody", time.Second)
	if v := sh.View(); v.Page != PageEnroll || !strings.Contains(v.Notice, "No one has @nobody yet.") {
		t.Fatalf("an unknown name: %+v", v)
	}
	go func() {
		time.Sleep(50 * time.Millisecond)
		home.approve(t, identifier, dev, rec.PublicKey)
	}()
	enrollNow(sh, t.Context(), "@mira", 5*time.Second)
	if v := sh.View(); v.Page != PageLocked {
		t.Fatalf("an approved key shows page %s: %s", v.Page, v.Notice)
	}
	rec, _ = holder.Load(filepath.Join(dir, "key.json"))
	if rec.Identifier != identifier || rec.Directory != home.accounts.URL() {
		t.Fatalf("the record names %s at %s", rec.Identifier, rec.Directory)
	}
	sh.Unlock(t.Context(), []byte(string(p)))
	hellos := home.hellosSeen()
	if !sh.Unlocked() || len(hellos) != 1 || hellos[0]["admission"] != nil || hellos[0]["kid"] != kid ||
		hellos[0]["display_name"] != "CYFR screen" {
		t.Fatalf("unlocked %v, hellos %v", sh.Unlocked(), hellos)
	}
	if c, _ := clients.Load(); c.ClientID != "pcl_1" || len(c.Certificate) == 0 {
		t.Fatalf("the client kept %+v", c)
	}
	sh.Lock("")

	again := device(t, home, dir, clients, "")
	again.Unlock(t.Context(), []byte(string(p)))
	if !again.Unlocked() || len(home.hellosSeen()) != 1 {
		t.Fatalf("the second unlock: unlocked %v, %d hellos", again.Unlocked(), len(home.hellosSeen()))
	}
	if home.heard(string(p)) {
		t.Fatal("CYFR heard the passphrase")
	}
}

// A key no device approves within the wait is said not to be on the
// account yet, and the record names no account.
func TestEnroll_AnUnapprovedKeyWaitsNoLonger(t *testing.T) {
	old := pollEvery
	pollEvery = 10 * time.Millisecond
	t.Cleanup(func() { pollEvery = old })
	home := newFakeHome(t)
	home.account(t, "mira")
	sh := device(t, home, t.TempDir(), &memoryClients{}, "")
	p := newSecret(t, sh)
	sh.Make([]byte(string(p)), []byte(string(p)))
	enrollNow(sh, t.Context(), "mira", 50*time.Millisecond)
	if v := sh.View(); v.Page != PageEnroll || !strings.Contains(v.Notice, "not on @mira's account yet") {
		t.Fatalf("an unapproved key: %+v", v)
	}
}

// A certificate the CYFR will not take any more (4408) is renewed on a new
// connection, proven by the key, and the new one kept; a certificate held
// for another key is not used, and the device says hello again.
func TestUnlock_RenewsAnExpiredCertificate(t *testing.T) {
	home := newFakeHome(t)
	clients := &memoryClients{}
	dir := t.TempDir()
	sh := device(t, home, dir, clients, "")
	p := enrolled(t, home, sh)
	sh.Lock("")
	held, _ := clients.Load()
	home.mu.Lock()
	home.stale = func(cert map[string]any) bool { return true }
	home.mu.Unlock()

	sh.Unlock(t.Context(), []byte(string(p)))
	renewed := clients.eventually(func(c ClientRecord) bool { return string(c.Certificate) != string(held.Certificate) })
	if !sh.Unlocked() || string(renewed.Certificate) == string(held.Certificate) {
		t.Fatalf("unlocked %v; the certificate was not renewed: %s", sh.Unlocked(), sh.View().Notice)
	}
	sh.Lock("")
	home.mu.Lock()
	home.stale = nil
	home.mu.Unlock()

	var cert map[string]any
	_ = json.Unmarshal(renewed.Certificate, &cert)
	cert["kid"] = "sha256:" + strings.Repeat("1", 64)
	renewed.Certificate, _ = json.Marshal(cert)
	_ = clients.Update(func(c *ClientRecord) bool { *c = renewed; return true })
	hellos := len(home.hellosSeen())
	again := device(t, home, dir, clients, "")
	again.Unlock(t.Context(), []byte(string(p)))
	if !again.Unlocked() || len(home.hellosSeen()) != hellos+1 {
		t.Fatalf("a certificate of another key: unlocked %v, %d hellos", again.Unlocked(), len(home.hellosSeen()))
	}
}

// A setup token handed to the shell is held until the first hello that
// brings it is admitted, and dropped then: a device admitted brings no
// capability again, so nothing keeps a copy.
func TestTheSetupTokenIsDroppedOnceItsHelloIsAdmitted(t *testing.T) {
	home := newFakeHome(t)
	sh := device(t, home, t.TempDir(), &memoryClients{}, home.setupToken)
	enrolled(t, home, sh)
	hellos := home.hellosSeen()
	if len(hellos) != 1 || hellos[0]["admission"].(map[string]any)["setup"] != home.setupToken {
		t.Fatalf("hellos %v", hellos)
	}
	if token, _ := sh.cfg.SetupToken(t.Context()); token != "" {
		t.Fatal("the shell still holds the setup token after its hello was admitted")
	}
}

// An invitation's code goes in the first hello as its one capability, is
// redeemed by it, and is held by nothing once that hello is admitted; a
// setup token, where there is one, goes in its place.
func TestAnInvitationsCodeGoesInTheFirstHelloAndIsDroppedOnceAdmitted(t *testing.T) {
	home := newFakeHome(t)
	home.invitation = randomB64(32)
	sh := invitedDevice(t, home, t.TempDir(), &memoryClients{}, "", home.invitation)
	enrolled(t, home, sh)
	hellos := home.hellosSeen()
	if len(hellos) != 1 || !reflect.DeepEqual(hellos[0]["admission"], map[string]any{"invitation": home.invitation}) ||
		!home.invitationUsed {
		t.Fatalf("hellos %v", hellos)
	}
	if sh.cfg.Invitation != "" {
		t.Fatal("the shell still holds the invitation's code after its hello was admitted")
	}

	home = newFakeHome(t)
	home.invitation = randomB64(32)
	sh = invitedDevice(t, home, t.TempDir(), &memoryClients{}, home.setupToken, home.invitation)
	enrolled(t, home, sh)
	if hellos := home.hellosSeen(); len(hellos) != 1 ||
		!reflect.DeepEqual(hellos[0]["admission"], map[string]any{"setup": home.setupToken}) || home.invitationUsed {
		t.Fatalf("hellos %v", hellos)
	}
	if sh.cfg.Invitation != "" {
		t.Fatal("the shell still holds the invitation's code after its hello was admitted")
	}
}

// The invitation's code the CYFR's entry keeps (Homes.Join) goes from
// the list's file once the device's first hello brought it and was
// admitted, or refused for good; after a pause it stays, as the shell's
// copy does. A code refused, for good or for a pause, keeps nobody outside
// who is in: a hello without it follows on this device, known to that CYFR
// or not, and the door lets this account's person in.
func TestAnInvitationsCodeTheEntryKeepsIsSpentByTheFirstHello(t *testing.T) {
	for _, c := range []struct {
		name        string
		used, pause bool
		keptAfter   bool
	}{
		{name: "admitted"},
		{name: "refused for good", used: true},
		{name: "after a pause", pause: true, keptAfter: true},
	} {
		t.Run(c.name, func(t *testing.T) {
			home := newFakeHome(t)
			home.invitation = randomB64(32)
			home.invitationUsed, home.invitationPause = c.used, c.pause
			dir := t.TempDir()
			f := Homes(filepath.Join(dir, "homes.json"))
			reach := linkOf(t, "")
			at := reach.Public().Address(reach.Port)
			invite := invitationOf(reach, home.invitation)
			if _, code, _, err := f.Join(invite); err != nil || code != home.invitation {
				t.Fatal(code, err)
			}
			sel, err := f.Select(at, Typed)
			if err != nil {
				t.Fatal(err)
			}
			if err := sel.Commit(); err != nil {
				t.Fatal(err)
			}
			sh := invitedDevice(t, home, dir, sel, "", home.invitation)
			p := keyed(t, home, sh)
			sh.Unlock(t.Context(), []byte(string(p)))
			hellos, without := home.hellosSeen(), 0
			if c.used || c.pause {
				without = 1
			}
			if !sh.Unlocked() || len(hellos) != 1+without ||
				!reflect.DeepEqual(hellos[0]["admission"], map[string]any{"invitation": home.invitation}) ||
				without == 1 && hellos[1]["admission"] != nil {
				t.Fatalf("unlocked %v, hellos %v: %s", sh.Unlocked(), hellos, sh.View().Notice)
			}
			list, err := f.Load()
			if err != nil {
				t.Fatal(err)
			}
			want := reach.String()
			if c.keptAfter {
				want = invite.String()
			}
			if got := list.Homes[at].Link; got != want {
				t.Fatalf("the file keeps the link %q, want %q", got, want)
			}
		})
	}
}

// A CYFR that refuses for good the code its entry keeps, and never let this
// device in, goes from the list, whichever press brought the code: its row
// would refuse every press. One whose door then lets the person in stays,
// as do one that paused and one that let this device in before, its client
// gone since.
func TestACodeRefusedForGoodTakesOffTheListACYFRThatNeverLetThisDeviceIn(t *testing.T) {
	for _, c := range []struct {
		name                  string
		pause, member, before bool
		listed                bool
	}{
		{name: "never let in, refused for good"},
		{name: "paused", pause: true, listed: true},
		{name: "the door lets the person in", member: true, listed: true},
		{name: "let in before", before: true, listed: true},
	} {
		t.Run(c.name, func(t *testing.T) {
			home := newFakeHome(t)
			home.invitation = randomB64(32)
			home.invitationUsed, home.invitationPause = !c.pause, c.pause
			dir := t.TempDir()
			f := Homes(filepath.Join(dir, "homes.json"))
			reach := linkOf(t, "")
			at := reach.Public().Address(reach.Port)
			if _, _, _, err := f.Join(invitationOf(reach, home.invitation)); err != nil {
				t.Fatal(err)
			}
			if c.before {
				if err := f.Update(func(l *HomeList) bool {
					rec := l.Homes[at]
					rec.Admitted = true
					l.Homes[at] = rec
					return true
				}); err != nil {
					t.Fatal(err)
				}
			}
			row, _, err := f.Row(at)
			if err != nil {
				t.Fatal(err)
			}
			sel, err := f.Select(at, row)
			if err != nil {
				t.Fatal(err)
			}
			sh := invitedDevice(t, home, dir, sel, "", home.invitation)
			p := keyed(t, home, sh)
			if !c.member {
				home.mu.Lock()
				home.members = map[string]bool{}
				home.mu.Unlock()
			}
			sh.Unlock(t.Context(), []byte(string(p)))
			list, err := f.Load()
			if _, held := list.Homes[at]; err != nil || held != c.listed || sh.Unlocked() != c.member {
				t.Fatalf("listed %v, unlocked %v (%v)", held, sh.Unlocked(), err)
			}
		})
	}
}

// A device's first hello that brought no setup token and no invitation,
// refused by the door of a CYFR this computer reaches by its link and was
// never let in at, is told as such (ErrNotOnDeviceList), in the door's
// own words: whoever it is, its way in is its request, allowed under
// Devices, or an invitation, which the app's request page says. At a CYFR
// reached by its address, and to a hello an invitation's code came in,
// the CYFR's sentence stands alone.
func TestAFirstHelloTheDoorRefusesAtALinkIsThisComputersRequestToAnswer(t *testing.T) {
	opened := func(clients *memoryClients) error {
		t.Helper()
		home, app, _ := appAt(t, func(c *Config) { c.Clients = clients })
		home.mu.Lock()
		home.openDoor, home.doorTells, home.members = false, true, map[string]bool{}
		home.mu.Unlock()
		_, err := app.shell.Open(t.Context())
		return err
	}
	byLink := &memoryClients{c: ClientRecord{Link: linkOf(t, "").String(), InstallKey: link.NewInstallKey()}}
	var refused *refusal.Error
	if err := opened(byLink); !errors.Is(err, ErrNotOnDeviceList) || !errors.As(err, &refused) || refused.Message != doorRefusal {
		t.Fatalf("by its link the hello answered %v", err)
	}
	if err := opened(&memoryClients{}); errors.Is(err, ErrNotOnDeviceList) || !errors.As(err, &refused) || refused.Message != doorRefusal {
		t.Fatalf("by its address the hello answered %v", err)
	}

	home, app, _ := appAt(t, func(c *Config) {
		c.Clients = &memoryClients{c: ClientRecord{Link: linkOf(t, "").String(), InstallKey: link.NewInstallKey()}}
		c.Invitation = randomB64(32)
	})
	home.mu.Lock()
	home.openDoor, home.invitationForAnother, home.members = false, true, map[string]bool{}
	home.mu.Unlock()
	if _, err := app.shell.Open(t.Context()); errors.Is(err, ErrNotOnDeviceList) || !errors.As(err, &refused) || refused.Class != "forbidden" {
		t.Fatalf("under an invitation the hello answered %v", err)
	}
}

// A hello under an invitation's code refused for good (the invitation
// used) drops the code; one refused for a pause keeps it. Either way the
// hello is said again without it, the door deciding: refused there too,
// what came of the code is the answer, and a CYFR that refused the code for
// good is taken off the list, never having let this device in. Once the
// door admits this account's person, the next unlock is let in: by a hello
// with no code, or after a pause by the code's again and then the door.
func TestAnInvitationsCodeRefusedForGoodIsDroppedAndAfterAPauseKept(t *testing.T) {
	for _, pause := range []bool{false, true} {
		home := newFakeHome(t)
		home.invitation = randomB64(32)
		home.invitationUsed, home.invitationPause = !pause, pause
		clients := &memoryClients{}
		sh := invitedDevice(t, home, t.TempDir(), clients, "", home.invitation)
		p := keyed(t, home, sh)
		home.mu.Lock()
		members := home.members
		home.members = map[string]bool{}
		home.mu.Unlock()
		sh.Unlock(t.Context(), []byte(string(p)))
		code := map[string]any{"invitation": home.invitation}
		hellos := home.hellosSeen()
		if sh.Unlocked() || len(hellos) != 2 || !reflect.DeepEqual(hellos[0]["admission"], code) || hellos[1]["admission"] != nil {
			t.Fatalf("pause %v: unlocked %v after hellos %v", pause, sh.Unlocked(), hellos)
		}
		if notice := sh.View().Notice; notice == "" || notice == doorRefusal {
			t.Fatalf("pause %v: the page says %q, not what came of the code", pause, notice)
		}
		if (sh.cfg.Invitation != "") != pause || clients.unlisted == pause {
			t.Fatalf("pause %v: the shell holds %q, unlisted %v", pause, sh.cfg.Invitation, clients.unlisted)
		}
		home.mu.Lock()
		home.members = members
		home.mu.Unlock()
		sh.Unlock(t.Context(), []byte(string(p)))
		hellos = home.hellosSeen()[2:]
		want := []any{nil}
		if pause {
			want = []any{code, nil}
		}
		var got []any
		for _, h := range hellos {
			got = append(got, h["admission"])
		}
		if !sh.Unlocked() || !reflect.DeepEqual(got, want) {
			t.Fatalf("pause %v: unlocked %v after the admissions %v", pause, sh.Unlocked(), got)
		}
	}
}

// The app keeps its key and the invitation's code before its hello: an
// answer that did not come, lost before the CYFR wrote the redemption or
// after, leaves the code with the shell, and the next unlock's hello under
// the same key brings it again and is admitted, the code spent once, by
// the redemption it makes or by the door for the account the lost one let
// in.
func TestALostAnswerToAnInvitationsHelloIsRecoveredByTheSameHelloAgain(t *testing.T) {
	for _, after := range []bool{false, true} {
		home := newFakeHome(t)
		home.invitation = randomB64(32)
		sh := invitedDevice(t, home, t.TempDir(), &memoryClients{}, "", home.invitation)
		p := keyed(t, home, sh)
		home.mu.Lock()
		identifier := ""
		for id := range home.members {
			identifier = id
		}
		delete(home.members, identifier)
		home.lostBefore, home.lostAfter = !after, after
		home.mu.Unlock()

		sh.Unlock(t.Context(), []byte(string(p)))
		home.mu.Lock()
		spent := home.invitationUsed
		home.mu.Unlock()
		if sh.Unlocked() || sh.cfg.Invitation != home.invitation || spent != after {
			t.Fatalf("after the commit %v: unlocked %v, holds %q, spent %v", after, sh.Unlocked(), sh.cfg.Invitation, spent)
		}

		sh.Unlock(t.Context(), []byte(string(p)))
		code := map[string]any{"invitation": home.invitation}
		hellos := home.hellosSeen()
		if !sh.Unlocked() || sh.cfg.Invitation != "" || len(hellos) != 2 ||
			!reflect.DeepEqual(hellos[0]["admission"], code) || !reflect.DeepEqual(hellos[1]["admission"], code) ||
			home.redeemedBy != identifier {
			t.Fatalf("after the commit %v: unlocked %v, holds %q, hellos %v: %s", after, sh.Unlocked(), sh.cfg.Invitation, hellos, sh.View().Notice)
		}
	}
}

// A device this CYFR certified already, given an invitation's code there
// (one to a chat of it), says hello under it before connecting, keeping
// its client; a code refused for good is dropped and the device connects
// with the certificate it holds.
func TestACertifiedDeviceGivenAnInvitationsCodeSaysHelloUnderItAndKeepsItsClient(t *testing.T) {
	for _, used := range []bool{false, true} {
		home := newFakeHome(t)
		home.invitation = randomB64(32)
		home.invitationUsed = used
		sh := device(t, home, t.TempDir(), &memoryClients{}, "")
		p := enrolled(t, home, sh)
		client := sh.here.ClientID
		sh.Lock("")
		sh.cfg.Invitation = home.invitation

		sh.Unlock(t.Context(), []byte(string(p)))
		hellos := home.hellosSeen()
		if !sh.Unlocked() || sh.here.ClientID != client || sh.cfg.Invitation != "" || len(hellos) != 2 ||
			!reflect.DeepEqual(hellos[1]["admission"], map[string]any{"invitation": home.invitation}) {
			t.Fatalf("used %v: unlocked %v, client %q for %q, holds %q, hellos %v: %s",
				used, sh.Unlocked(), sh.here.ClientID, client, sh.cfg.Invitation, hellos, sh.View().Notice)
		}
	}
}

// A CYFR past one of its bounds on joining answers the device channel's
// upgrade 429 with its own refusal: the hello is told the CYFR's sentence,
// too many joining at once or this computer asking too often, a pause; a
// 429 with no refusal this app reads is told as a bound all the same.
func TestAJoiningSocketRefused429IsToldInTheCYFRsWords(t *testing.T) {
	for body, said := range map[string]string{
		`{"code":"rate_limited","message":"This computer asked this CYFR too often just now. Try again in a minute."}`: "This computer asked this CYFR too often just now. Try again in a minute.",
		``: refusal.Busy,
	} {
		full := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusTooManyRequests)
			io.WriteString(w, body)
		}))
		t.Cleanup(full.Close)
		d := Dialer{Address: full.URL, Client: full.Client()}
		_, err := d.Hello(t.Context(), Hello{Admission: map[string]any{"invitation": "x"}}, nil, nil, nil, nil)
		var refused *refusal.Error
		if !errors.As(err, &refused) || refused.Message != said || !refused.Pause() {
			t.Fatalf("the hello answered %v", err)
		}
	}
}

func TestExistingClientWithoutACertificateBringsTheChatInvitation(t *testing.T) {
	home := newFakeHome(t)
	home.invitation = randomB64(32)
	dir, clients := t.TempDir(), &memoryClients{}
	sh := device(t, home, dir, clients, "")
	p := enrolled(t, home, sh)
	sh.Lock("")
	if err := clients.Update(func(c *ClientRecord) bool {
		c.Certificate = nil
		return true
	}); err != nil {
		t.Fatal(err)
	}
	again := invitedDevice(t, home, dir, clients, "", home.invitation)
	again.Unlock(t.Context(), []byte(string(p)))
	hellos := home.hellosSeen()
	if len(hellos) != 2 || !reflect.DeepEqual(hellos[1]["admission"], map[string]any{"invitation": home.invitation}) {
		t.Fatal("the invitation was missing when this client said hello again")
	}
}

func TestAnInvitationRefusedForThisAccountKeepsItsExplanation(t *testing.T) {
	home := newFakeHome(t)
	home.invitation = randomB64(32)
	home.invitationForAnother = true
	sh := device(t, home, t.TempDir(), &memoryClients{}, "")
	p := enrolled(t, home, sh)
	sh.Lock("")
	sh.cfg.Invitation = home.invitation
	sh.Unlock(t.Context(), []byte(string(p)))
	if !strings.Contains(sh.View().Notice, "only for @ada") {
		t.Fatal("the invitation's refusal was lost on a computer with a saved certificate")
	}
}

// A member's app given a chat's invitation whose hello the CYFR pauses (a
// full chat answers so for a person already here, a registry that did not
// answer for a named one) still opens the CYFR it belongs to.
func TestACertifiedDeviceWhoseInvitationPausesStillOpensItsCYFR(t *testing.T) {
	home := newFakeHome(t)
	home.invitation = randomB64(32)
	home.invitationPause = true
	sh := device(t, home, t.TempDir(), &memoryClients{}, "")
	p := enrolled(t, home, sh)
	sh.Lock("")
	sh.cfg.Invitation = home.invitation
	sh.Unlock(t.Context(), []byte(string(p)))
	if !sh.Unlocked() {
		t.Fatalf("a member's own CYFR stayed shut while its chat's invitation paused: %s", sh.View().Notice)
	}
}

// A client of this CYFR's whose certificate is gone, holding a chat's
// code whose hello the CYFR pauses (a full chat, a registry that did not
// answer), still opens the CYFR it belongs to, the code kept for later.
func TestAClientWithoutACertificateWhoseChatCodePausesStillOpensItsCYFR(t *testing.T) {
	home := newFakeHome(t)
	home.invitation = randomB64(32)
	dir, clients := t.TempDir(), &memoryClients{}
	sh := device(t, home, dir, clients, "")
	p := enrolled(t, home, sh)
	sh.Lock("")
	if err := clients.Update(func(c *ClientRecord) bool {
		c.Certificate = nil
		return true
	}); err != nil {
		t.Fatal(err)
	}
	home.mu.Lock()
	home.invitationPause = true
	home.mu.Unlock()
	again := invitedDevice(t, home, dir, clients, "", home.invitation)
	again.Unlock(t.Context(), []byte(string(p)))
	if !again.Unlocked() {
		t.Fatalf("a member's own CYFR stayed shut while its chat's code paused: %s", again.View().Notice)
	}
	if again.cfg.Invitation != home.invitation {
		t.Fatalf("the paused code was not kept for later: %q", again.cfg.Invitation)
	}
}

// A client of this CYFR's without a certificate, taken off it and invited
// again, whose code pauses: the hello without it is refused too, and the
// person reads what came of their code, not that they are not invited.
func TestAClientTakenOffWhoseCodePausesReadsTheCodesAnswer(t *testing.T) {
	home := newFakeHome(t)
	home.invitation = randomB64(32)
	dir, clients := t.TempDir(), &memoryClients{}
	sh := device(t, home, dir, clients, "")
	p := enrolled(t, home, sh)
	sh.Lock("")
	if err := clients.Update(func(c *ClientRecord) bool {
		c.Certificate = nil
		return true
	}); err != nil {
		t.Fatal(err)
	}
	home.mu.Lock()
	home.invitationPause, home.doorTells = true, true
	home.members = map[string]bool{}
	home.mu.Unlock()
	again := invitedDevice(t, home, dir, clients, "", home.invitation)
	again.Unlock(t.Context(), []byte(string(p)))
	if again.Unlocked() {
		t.Fatal("a CYFR that does not admit this person opened")
	}
	if notice := again.View().Notice; !strings.Contains(notice, "CYFR could not answer just now") ||
		strings.Contains(notice, doorRefusal) {
		t.Fatalf("the person read the door's refusal, not what came of their code: %s", notice)
	}
	if again.cfg.Invitation != home.invitation {
		t.Fatalf("the paused code was not kept for later: %q", again.cfg.Invitation)
	}
}

// A certified device whose invitation the CYFR refuses for good, and whose
// certificate it no longer takes (its standing ended there meanwhile), says
// hello afresh without the code, the door deciding: let in again, it opens
// with a new certificate, and the person reads what came of the code.
func TestACertificateEndedBehindARefusedCodeSaysHelloAfresh(t *testing.T) {
	home := newFakeHome(t)
	home.invitation = randomB64(32)
	home.invitationForAnother = true
	clients := &memoryClients{}
	sh := device(t, home, t.TempDir(), clients, "")
	p := enrolled(t, home, sh)
	sh.Lock("")
	home.endStanding()
	sh.cfg.Invitation = home.invitation
	sh.Unlock(t.Context(), []byte(string(p)))
	hellos := home.hellosSeen()
	if !sh.Unlocked() || !strings.Contains(sh.View().Notice, "only for @ada") || len(hellos) != 3 ||
		hellos[2]["admission"] != nil {
		t.Fatalf("unlocked %v, said %q, hellos %v", sh.Unlocked(), sh.View().Notice, hellos)
	}
}

// What a lock or a sign-out ended writes nothing to the CYFR's entry: a
// code's end that comes after it stays off the list of the account it was
// pressed under, as the code's admission does.
func TestAShellsEndedGenerationWritesNothingToItsEntry(t *testing.T) {
	for _, ended := range []bool{false, true} {
		code := randomB64(32)
		invited := invitationOf(linkOf(t, ""), code).String()
		clients := &memoryClients{c: ClientRecord{Link: invited}}
		sh := invitedDevice(t, newFakeHome(t), t.TempDir(), clients, "", code)
		_, give, ok := sh.take(t.Context())
		if !ok {
			t.Fatal("the shell was not taken")
		}
		var locked func()
		if ended {
			locked, _ = sh.end(nil)
		}
		sh.dropInvitation()
		give()
		if locked != nil {
			locked()
		}
		if kept, _ := clients.Load(); (kept.Link == invited) != ended {
			t.Fatalf("ended %v: the entry keeps %q", ended, kept.Link)
		}
	}
}
