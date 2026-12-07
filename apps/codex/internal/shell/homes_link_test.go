// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tailscale/tailcat"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/link"
)

// linkOf is the link vectors' link of role, from tests/fixtures/link.json.
func linkOf(t *testing.T, role string) link.Link {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "link.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		Links []struct {
			Text string `json:"text"`
			Role string `json:"role"`
		} `json:"links"`
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	for _, row := range v.Links {
		if row.Role == role {
			l, err := link.ParseLink(row.Text)
			if err != nil {
				t.Fatal(err)
			}
			return l
		}
	}
	t.Fatalf("link.json holds no %q link", role)
	return link.Link{}
}

// A link's CYFR is kept from its first Join at its private address, with
// the link that only reaches and a new installation key, moving the
// list's count; every later Join answers that same key, a setup link's
// too, whose token is never kept, and a link given anew for the same
// server replaces the one kept. A folder's entry at that address, and one
// being forgotten, are refused, and nothing is written for them.
func TestJoinKeepsOneInstallationKeyFromTheFirstPaste(t *testing.T) {
	f := Homes(filepath.Join(t.TempDir(), "homes.json"))
	reach, setup := linkOf(t, ""), linkOf(t, "setup")
	home := reach.Public().Address(reach.Port)

	key, code, opened, err := f.Join(setup)
	if err != nil || opened || code != "" {
		t.Fatal(opened, code, err)
	}
	if _, err := link.ParseInstallKey(key); err != nil {
		t.Fatalf("Join answered %q: %v", key, err)
	}
	l := listOf(t, f)
	if want := (ClientRecord{Link: reach.String(), InstallKey: key, Generation: 1}); !sameRecord(l.Homes[home], want) || l.Generations != 1 || l.Last != "" {
		t.Fatalf("the list after a first Join is %+v", l)
	}
	raw, _ := os.ReadFile(string(f))
	if strings.Contains(string(raw), setup.Secret) {
		t.Fatalf("the list keeps the setup token: %s", raw)
	}
	if again, _, opened, err := f.Join(reach); err != nil || again != key || opened {
		t.Fatalf("a second Join answered %q, opened %v, %v", again, opened, err)
	}
	if l := listOf(t, f); l.Generations != 1 {
		t.Fatalf("a second Join moved the count: %+v", l)
	}

	// The same server's link with its relay region chosen again: another
	// tailcat address for the same key, at the same port.
	ci, err := tailcat.ParseAddr(reach.Tailcat)
	if err != nil || len(ci.Region) == 0 || len(ci.Region[0].Nodes) == 0 {
		t.Fatalf("the vector's address reads as %+v, %v", ci, err)
	}
	ci.Region[0].Nodes[0].HostName = "moved.example.com"
	moved := reach
	moved.Tailcat = ci.Addr()
	if moved.String() == reach.String() || moved.Public() != reach.Public() {
		t.Fatal("the link given anew is not another link of the same server")
	}
	if again, _, opened, err := f.Join(moved); err != nil || again != key || opened {
		t.Fatalf("a link given anew answered %q, opened %v, %v", again, opened, err)
	}
	if l := listOf(t, f); len(l.Homes) != 1 || l.Homes[home].Link != moved.String() || l.Homes[home].InstallKey != key {
		t.Fatalf("a link given anew left the list %+v", l)
	}
	// Opened once, its entry names the account service it kept a
	// ceremony's storage for: Join says so.
	sel, err := f.Select(home, account.DefaultDirectory, true, Typed)
	if err != nil {
		t.Fatal(err)
	}
	if err := sel.Commit("https://cyfr.run"); err != nil {
		t.Fatal(err)
	}
	if again, _, opened, err := f.Join(moved); err != nil || again != key || !opened {
		t.Fatalf("a Join after the CYFR opened answered %q, opened %v, %v", again, opened, err)
	}
	// Its CYFR naming another account service ends that approval, and
	// not what says it opened here.
	if err := f.EndApproval(home, "https://accounts.example.com/directory"); err != nil {
		t.Fatal(err)
	}
	if l := listOf(t, f); l.Homes[home].Directory != "" {
		t.Fatalf("the approval stands: %+v", l.Homes[home])
	}
	if _, _, opened, err := f.Join(moved); err != nil || !opened {
		t.Fatalf("a Join after its approval ended answered opened %v, %v", opened, err)
	}

	if err := f.Update(func(l *HomeList) bool {
		rec := l.Homes[home]
		rec.Forgetting = true
		l.Homes[home] = rec
		return true
	}); err != nil {
		t.Fatal(err)
	}
	if _, _, _, err := f.Join(reach); err == nil {
		t.Error("a Join of an entry being forgotten was taken")
	}

	folder := Homes(filepath.Join(t.TempDir(), "homes.json"))
	sel, _ = folder.SelectLocal(home, "/srv/cyfr", Typed)
	if err := sel.Commit(""); err != nil {
		t.Fatal(err)
	}
	before, _ := os.ReadFile(string(folder))
	if _, _, _, err := folder.Join(reach); err == nil {
		t.Error("a Join of a folder's entry was taken")
	}
	if after, _ := os.ReadFile(string(folder)); string(after) != string(before) {
		t.Error("a refused Join wrote the list")
	}
}

// invitationOf is reach's server's invitation link with code.
func invitationOf(reach link.Link, code string) link.Link {
	reach.Role, reach.Secret = link.Invite, code
	return reach
}

// An invitation's link pasted is kept whole in its CYFR's entry, its code
// with it, while this device is not admitted there: a link pasted again
// without a code keeps it, a newer invitation's replaces it, and spending
// it leaves the link alone. An admitted device's entry keeps none, and
// Forgotten takes it with the entry.
func TestJoinKeepsAnInvitationsCodeUntilItIsSpent(t *testing.T) {
	f := Homes(filepath.Join(t.TempDir(), "homes.json"))
	reach, setup, other := linkOf(t, ""), linkOf(t, "setup"), linkOf(t, "invite")
	home := reach.Public().Address(reach.Port)
	invite, newer := invitationOf(reach, other.Secret), invitationOf(reach, randomB64(32))
	file := func() ClientRecord {
		t.Helper()
		return listOf(t, f).Homes[home]
	}

	key, code, _, err := f.Join(invite)
	if err != nil || code != invite.Secret || file().Link != invite.String() || file().InstallKey != key {
		t.Fatalf("the first Join answered %q, %v and keeps %+v", code, err, file())
	}
	for _, again := range []link.Link{reach, setup} {
		if _, code, _, err := f.Join(again); err != nil || code != invite.Secret || file().Link != invite.String() {
			t.Fatalf("a %q link given again answered %q, %v and keeps %+v", again.Role, code, err, file())
		}
	}
	if _, code, _, err := f.Join(newer); err != nil || code != newer.Secret || file().Link != newer.String() {
		t.Fatalf("a newer invitation answered %q, %v and keeps %+v", code, err, file())
	}

	sel, err := f.Select(home, account.DefaultDirectory, true, Typed)
	if err != nil {
		t.Fatal(err)
	}
	if err := sel.Commit("https://cyfr.run"); err != nil || file().Link != newer.String() {
		t.Fatalf("the CYFR opened keeps %+v, %v", file(), err)
	}
	if err := sel.Update(func(c *ClientRecord) bool { return c.spend(invite.Secret) }); err != nil || file().Link != newer.String() {
		t.Fatalf("spending another code left %+v, %v", file(), err)
	}
	if err := sel.Update(func(c *ClientRecord) bool { return c.spend(newer.Secret) }); err != nil || file().Link != reach.String() {
		t.Fatalf("spending its code left %+v, %v", file(), err)
	}

	if err := sel.Update(func(c *ClientRecord) bool { c.ClientID = "pcl_1"; return true }); err != nil {
		t.Fatal(err)
	}
	if _, code, _, err := f.Join(invite); err != nil || code != "" || file().Link != reach.String() {
		t.Fatalf("an admitted device's Join of an invitation answered %q, %v and keeps %+v", code, err, file())
	}
	if err := sel.Update(func(c *ClientRecord) bool { c.ClientID = ""; return true }); err != nil {
		t.Fatal(err)
	}
	if _, _, _, err := f.Join(invite); err != nil || file().Link != invite.String() {
		t.Fatalf("the code is not kept again: %+v, %v", file(), err)
	}
	rec, held, err := f.Forgetting(home)
	if err != nil || !held {
		t.Fatal(held, err)
	}
	if err := f.Forgotten(home, rec.Generation); err != nil {
		t.Fatal(err)
	}
	if raw, _ := os.ReadFile(string(f)); strings.Contains(string(raw), invite.Secret) {
		t.Fatalf("the forgotten CYFR's code is kept: %s", raw)
	}
}

// A list whose entry holds a link and an installation key is read only
// where they are that entry's: a link that only reaches or an
// invitation's, of this version,
// naming the entry's own private address, with a key in its one form, on
// an entry that is no folder's. Any other is refused, and the file is not
// written over.
func TestAListReadsALinkOnlyAtItsOwnPrivateAddress(t *testing.T) {
	reach, setup, other := linkOf(t, ""), linkOf(t, "setup"), linkOf(t, "invite")
	home := reach.Public().Address(reach.Port)
	key := link.NewInstallKey()
	good := ClientRecord{Link: reach.String(), InstallKey: key, Generation: 1}
	for _, c := range []struct {
		name string
		at   string
		rec  ClientRecord
		ok   bool
	}{
		{"a link and its key", home, good, true},
		{"an invitation's link and its key", home, ClientRecord{Link: invitationOf(reach, other.Secret).String(), InstallKey: key, Generation: 1}, true},
		{"a setup link", home, ClientRecord{Link: setup.String(), InstallKey: key, Generation: 1}, false},
		{"another server's link", home, ClientRecord{Link: other.String(), InstallKey: key, Generation: 1}, false},
		{"its link at another port", strings.Replace(home, ":4000", ":4010", 1), good, false},
		{"a link without a key", home, ClientRecord{Link: reach.String(), Generation: 1}, false},
		{"a key without a link", home, ClientRecord{InstallKey: key, Generation: 1}, false},
		{"a key in another form", home, ClientRecord{Link: reach.String(), InstallKey: strings.TrimPrefix(key, "privkey:"), Generation: 1}, false},
		{"a link on a folder's entry", home, ClientRecord{Project: "/srv/cyfr", Link: reach.String(), InstallKey: key, Generation: 1}, false},
		{"a newer link", home, ClientRecord{Link: strings.Replace(reach.String(), "/link/1/", "/link/2/", 1), InstallKey: key, Generation: 1}, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			f := Homes(filepath.Join(t.TempDir(), "homes.json"))
			raw, _ := json.Marshal(HomeList{Version: HomesVersion, Homes: map[string]ClientRecord{c.at: c.rec}, Generations: 1})
			if err := os.WriteFile(string(f), raw, 0o600); err != nil {
				t.Fatal(err)
			}
			_, err := f.Load()
			if (err == nil) != c.ok {
				t.Fatalf("Load = %v", err)
			}
			if err != nil && strings.Contains(err.Error(), strings.TrimPrefix(key, "privkey:")) {
				t.Errorf("the refusal quotes the key: %v", err)
			}
			if after, _ := os.ReadFile(string(f)); string(after) != string(raw) {
				t.Error("the list was written over")
			}
		})
	}
}
