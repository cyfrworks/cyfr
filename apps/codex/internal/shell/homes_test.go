// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// sameRecord is whether two records hold the same fields, the certificates
// compared as JSON.
func sameRecord(a, b ClientRecord) bool {
	x, _ := json.Marshal(a)
	y, _ := json.Marshal(b)
	return string(x) == string(y)
}

func listOf(t *testing.T, f Homes) HomeList {
	t.Helper()
	l, err := f.Load()
	if err != nil {
		t.Fatal(err)
	}
	return l
}

func admit(t *testing.T, sel *Selection, id, cert string) {
	t.Helper()
	if err := sel.Update(func(c *ClientRecord) bool {
		c.ClientID, c.Certificate = id, json.RawMessage(cert)
		return true
	}); err != nil {
		t.Fatal(err)
	}
}

// Each CYFR of the list keeps its own standing: an entry is added only
// once the app opened its CYFR or that CYFR admitted this device, a CYFR
// opened later is the one selected last without touching another's
// client, and an address is a folder's or a CYFR elsewhere for good.
func TestTheListKeepsEachCYFRsStandingApart(t *testing.T) {
	const a, b, box = "https://a.example.com", "https://b.example.com", "http://localhost:4000"
	f := Homes(filepath.Join(t.TempDir(), "homes.json"))

	// Selecting writes nothing; nor does a refused first hello's forget.
	sel, err := f.Select(a, Typed)
	if err != nil {
		t.Fatal(err)
	}
	if err := sel.Update(func(c *ClientRecord) bool { c.Certificate = nil; return true }); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(string(f)); !os.IsNotExist(err) {
		t.Fatalf("a selection neither opened nor admitted wrote the list (%v)", err)
	}
	if err := sel.Commit(); err != nil {
		t.Fatal(err)
	}
	admit(t, sel, "pcl_a", `{"a":1}`)
	atA := ClientRecord{Name: "CYFR", ClientID: "pcl_a", Certificate: json.RawMessage(`{"a": 1}`), Generation: 2, Admitted: true}
	if l := listOf(t, f); !sameRecord(l.Homes[a], atA) || l.Last != a {
		t.Fatalf("the CYFR opened and admitted is %+v, last %q", l.Homes[a], l.Last)
	}

	// Another CYFR, admitted before it was opened: added by its admission,
	// and selected last once opened; the first keeps its client.
	other, _ := f.Select(b, Typed)
	admit(t, other, "pcl_b", `{"b":1}`)
	if err := other.Commit(); err != nil {
		t.Fatal(err)
	}
	l := listOf(t, f)
	if !sameRecord(l.Homes[a], atA) || l.Homes[b].ClientID != "pcl_b" || l.Homes[b].Name != "CYFR 2" ||
		l.Homes[b].Generation != 3 || l.Last != b {
		t.Fatalf("a second CYFR made the list %+v", l)
	}

	// The same CYFR again: its client and its name stay.
	again, _ := f.Select(a, Typed)
	if c, _ := again.Load(); c.ClientID != "pcl_a" {
		t.Fatalf("the same CYFR selected again dropped its client: %+v", c)
	}
	if err := again.Commit(); err != nil {
		t.Fatal(err)
	}
	if l := listOf(t, f); !sameRecord(l.Homes[a], atA) || l.Last != a {
		t.Fatalf("committed %+v", l)
	}

	// A folder's CYFR: the address is that folder's, never a CYFR
	// elsewhere's, and never another folder's.
	here, err := f.SelectLocal(box, "/home/ada/cyfr", "", Typed)
	if err != nil {
		t.Fatal(err)
	}
	if err := here.Commit(); err != nil {
		t.Fatal(err)
	}
	if l := listOf(t, f); !sameRecord(l.Homes[box], ClientRecord{Project: "/home/ada/cyfr", Generation: 4}) || l.Last != box {
		t.Fatalf("the folder's CYFR is %+v", l)
	}
	if _, err := f.Select(box, Typed); err == nil || !strings.Contains(err.Error(), "/home/ada/cyfr") {
		t.Fatalf("a folder's entry was taken as a CYFR elsewhere: %v", err)
	}
	if _, err := f.SelectLocal(box, "/home/ada/other", "", Typed); err == nil {
		t.Fatal("another folder took a folder's address")
	}
	if _, err := f.SelectLocal(a, "/home/ada/cyfr", "", Typed); err == nil {
		t.Fatal("a folder took a CYFR elsewhere's address")
	}
}

// A folder's entry is of one CYFR, by its id. Another that is set up there at
// the same address is selected as one the list does not hold, whatever the
// person pressed: with no client and no name of the one before, whose place it
// takes once it is written, and not before. The same one keeps all it had.
func TestAnotherCYFRInTheSameFolderIsNoneOfTheOneBefore(t *testing.T) {
	const at, folder = "http://localhost:4000", "/home/ada/cyfr"
	admits := func(client string) func(*ClientRecord) bool {
		return func(c *ClientRecord) bool {
			c.ClientID, c.Certificate = client, json.RawMessage(`{"client":"`+client+`"}`)
			return true
		}
	}
	for name, writes := range map[string]func(*Selection) error{
		"admitted": func(s *Selection) error { return s.Update(admits("pcl_b")) },
		"opened":   (*Selection).Commit,
	} {
		t.Run(name, func(t *testing.T) {
			f := Homes(filepath.Join(t.TempDir(), "homes.json"))
			selects := func(id string, from Row) *Selection {
				t.Helper()
				s, err := f.SelectLocal(at, folder, id, from)
				if err != nil {
					t.Fatal(err)
				}
				return s
			}
			err := errors.Join(selects("one", Typed).Update(admits("pcl_a")), f.Name(at, "Mine"))
			if err != nil {
				t.Fatal(err)
			}
			had := listOf(t, f).Homes[at]
			if rec, _ := selects("one", Typed).Load(); !sameRecord(rec, had) || rec.ClientID != "pcl_a" || rec.Name != "Mine" {
				t.Fatalf("the same CYFR is selected as %+v", rec)
			}
			row, _, err := f.Row(at)
			if err != nil {
				t.Fatal(err)
			}
			next, late := selects("two", row), selects("one", row)
			if rec, _ := next.Load(); rec.ClientID != "" || rec.Certificate != nil || rec.Name != "" || rec.Admitted || rec.Home != "two" {
				t.Errorf("another CYFR is selected as %+v", rec)
			}
			// What a shell drops of a standing it never had writes nothing.
			if err := next.Update(func(c *ClientRecord) bool { c.Certificate = nil; return true }); err != nil {
				t.Error(err)
			}
			if rec := listOf(t, f).Homes[at]; !sameRecord(rec, had) {
				t.Errorf("before it is written the list holds %+v", rec)
			}
			if err := writes(next); err != nil {
				t.Fatal(err)
			}
			rec := listOf(t, f).Homes[at]
			if rec.Home != "two" || rec.Project != folder || rec.ClientID == "pcl_a" || rec.Generation <= had.Generation {
				t.Errorf("the list holds %+v", rec)
			}
			if err := late.Commit(); err == nil {
				t.Error("the CYFR before took its place back")
			}
		})
	}
}

// An entry gone from the list stays gone: a selection bound to it, writing
// late, recreates nothing, and its commit is refused.
func TestAWriterOfAnEntryGoneWritesNothing(t *testing.T) {
	const a = "https://a.example.com"
	f := Homes(filepath.Join(t.TempDir(), "homes.json"))
	sel, _ := f.Select(a, Typed)
	if err := sel.Commit(); err != nil {
		t.Fatal(err)
	}
	admit(t, sel, "pcl_a", `{"a":1}`)
	removeAt(t, f, a)
	admit(t, sel, "pcl_a", `{"a":2}`)
	if err := sel.Commit(); err == nil {
		t.Fatal("a selection of an entry gone committed")
	}
	if l := listOf(t, f); len(l.Homes) != 0 || l.Last != "" {
		t.Fatalf("a late writer recreated the entry: %+v", l)
	}
}

// removeAt takes the entry at home out of f, as a Forget's end does.
func removeAt(t *testing.T, f Homes, home string) {
	t.Helper()
	if err := f.Update(func(l *HomeList) bool { l.remove(home); return true }); err != nil {
		t.Fatal(err)
	}
}

// A renewal that arrives after the CYFR admitted this device anew, under
// another client, leaves the new admission's certificate as it is.
func TestALateRenewalLeavesANewerAdmission(t *testing.T) {
	const a = "https://a.example.com"
	f := Homes(filepath.Join(t.TempDir(), "homes.json"))
	first, _ := f.Select(a, Typed)
	if err := first.Commit(); err != nil {
		t.Fatal(err)
	}
	old, _ := f.Select(a, Typed)
	replacement, _ := f.Select(a, Typed)
	admit(t, replacement, "pcl_new", `{"client":"new"}`)
	if err := old.Update(func(c *ClientRecord) bool { c.Certificate = json.RawMessage(`{"client":"old"}`); return true }); err != nil {
		t.Fatal(err)
	}
	if c := listOf(t, f).Homes[a]; c.ClientID != "pcl_new" || !strings.Contains(string(c.Certificate), `"new"`) {
		t.Fatalf("a late renewal replaced the newer admission: %+v", c)
	}
	// Its own renewal, the same client's next certificate, still lands.
	if err := replacement.Update(func(c *ClientRecord) bool { c.Certificate = json.RawMessage(`{"client":"new","n":2}`); return true }); err != nil {
		t.Fatal(err)
	}
	if c := listOf(t, f).Homes[a]; !strings.Contains(string(c.Certificate), `"n": 2`) {
		t.Fatalf("the admission's own renewal was lost: %+v", c)
	}
}

// A selection begun where the list held nothing adds nothing once an entry
// came and went there meanwhile.
func TestASelectionOfAnAddressThatCameAndWentAddsNothing(t *testing.T) {
	const a = "https://a.example.com"
	f := Homes(filepath.Join(t.TempDir(), "homes.json"))
	pending, _ := f.Select(a, Typed)
	added, _ := f.Select(a, Typed)
	if err := added.Commit(); err != nil {
		t.Fatal(err)
	}
	removeAt(t, f, a)
	admit(t, pending, "pcl_late", `{"client":"late"}`)
	if err := pending.Commit(); err == nil {
		t.Fatal("a selection of an address that came and went committed")
	}
	if l := listOf(t, f); len(l.Homes) != 0 || l.Last != "" {
		t.Fatalf("a late writer recreated the entry: %+v", l)
	}
	// A selection begun after, of the same address, adds it.
	again, _ := f.Select(a, Typed)
	if err := again.Commit(); err != nil {
		t.Fatal(err)
	}
	if l := listOf(t, f); l.Last != a || len(l.Gone) != 0 {
		t.Fatalf("the address added again is %+v", l)
	}
}

// A selection begun from a row (a press of one, or of the last one opened)
// updates that row alone: it is refused once the list no longer holds the
// same entry, whether a Forget ended before it began, between its start
// and its commit, or before an admission it writes, and it adds none on any
// of them; one the list still holds commits as any other.
func TestASelectionBegunFromARowAddsNoCYFR(t *testing.T) {
	const a = "https://a.example.com"
	f := Homes(filepath.Join(t.TempDir(), "homes.json"))
	if _, _, err := f.Row(a); !IsUnkept(err) {
		t.Fatalf("a row the list does not hold was taken: %v", err)
	}
	keep := func() Row {
		sel, _ := f.Select(a, Typed)
		if err := sel.Commit(); err != nil {
			t.Fatal(err)
		}
		row, _, err := f.Row(a)
		if err != nil {
			t.Fatal(err)
		}
		return row
	}
	forget := func() {
		if err := f.Forget(a); err != nil {
			t.Fatal(err)
		}
	}
	unheld := func(road string) {
		t.Helper()
		if l := listOf(t, f); len(l.Homes) != 0 || l.Last != "" {
			t.Fatalf("%s added the CYFR forgotten: %+v", road, l)
		}
	}

	row := keep()
	forget()
	if _, err := f.Select(a, row); !IsUnkept(err) {
		t.Fatalf("a row forgotten before its selection began was selected: %v", err)
	}
	if _, err := f.SelectLocal(a, "/home/ada/cyfr", "", row); !IsUnkept(err) {
		t.Fatalf("a row forgotten before its folder's selection began was selected: %v", err)
	}
	unheld("a selection of a row forgotten")

	sel, err := f.Select(a, keep())
	if err != nil {
		t.Fatal(err)
	}
	forget()
	if err := sel.Commit(); err == nil {
		t.Fatal("a commit of a row forgotten meanwhile was taken")
	}
	unheld("a commit")

	sel, _ = f.Select(a, keep())
	forget()
	if err := sel.Update(func(r *ClientRecord) bool {
		r.ClientID, r.Certificate = "pcl_a", json.RawMessage(`{"a": 1}`)
		return true
	}); err != nil {
		t.Fatal(err)
	}
	unheld("an admission")

	kept, err := f.Select(a, keep())
	if err != nil {
		t.Fatal(err)
	}
	if err := kept.Commit(); err != nil {
		t.Fatalf("a CYFR the list holds was refused: %v", err)
	}
	if l := listOf(t, f); l.Last != a || len(l.Homes) != 1 {
		t.Fatalf("the list is %+v", l)
	}
}

// A file that is not this list is refused whole and left as it is.
func TestAListItCannotReadIsRefusedAndKept(t *testing.T) {
	for name, raw := range map[string]string{
		"not JSON":               `{"homes":`,
		"cut short":              `{"version":1,"homes":{"https://a.example.com":{"generation":1}},"generati`,
		"a brace after it":       `{"version":1,"homes":{},"generations":0}}`,
		"a second list after it": `{"version":1,"homes":{},"generations":0}{"version":1,"homes":{},"generations":0}`,
		"a gone entry held":      `{"version":1,"homes":{"https://a.example.com":{"generation":1}},"generations":2,"gone":{"https://a.example.com":2}}`,
		"another version":        `{"version":2,"homes":{},"generations":0}`,
		"an address unspelled":   `{"version":1,"homes":{"https://A.example.com/":{"generation":1}},"generations":1}`,
		"an entry unnumbered":    `{"version":1,"homes":{"https://a.example.com":{}},"generations":1}`,
		"a number never given":   `{"version":1,"homes":{"https://a.example.com":{"generation":2}},"generations":1}`,
		"a folder from nowhere":  `{"version":1,"homes":{"http://localhost:4000":{"project":"cyfr","generation":1}},"generations":1}`,
		"a last it lacks":        `{"version":1,"homes":{},"last":"https://a.example.com","generations":0}`,
	} {
		t.Run(name, func(t *testing.T) {
			f := Homes(filepath.Join(t.TempDir(), "homes.json"))
			if err := os.WriteFile(string(f), []byte(raw), 0o600); err != nil {
				t.Fatal(err)
			}
			if _, err := f.Load(); err == nil {
				t.Fatal("read")
			}
			sel, _ := f.Select("https://b.example.com", Typed)
			if sel != nil {
				t.Fatal("a selection over a list it cannot read")
			}
			err := f.Update(func(l *HomeList) bool { return true })
			if after, _ := os.ReadFile(string(f)); err == nil || string(after) != raw {
				t.Fatalf("the list was written over (%v): %s", err, after)
			}
			// Nor does a selection begun before the file went bad write it.
			sound := Homes(filepath.Join(t.TempDir(), "homes.json"))
			early, err := sound.Select("https://b.example.com", Typed)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(string(sound), []byte(raw), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := early.Commit(); err == nil {
				t.Fatal("a commit over a file that is not a list went on")
			}
			if after, _ := os.ReadFile(string(sound)); string(after) != raw {
				t.Fatalf("a commit wrote over the file: %s", after)
			}
		})
	}
}

// A box's list written before its entries lost a field is read as what it
// still is, every CYFR with its client, one that holds a client as let in,
// and its next write drops the rest.
func TestAListOfEntriesWithRetiredFieldsIsRead(t *testing.T) {
	const a, b = "https://a.example.com", "https://b.example.com"
	f := Homes(filepath.Join(t.TempDir(), "homes.json"))
	if err := os.WriteFile(string(f), []byte(`{"version":1,"homes":{"`+a+`":{"directory":"https://cyfr.run","client_id":"pcl_a",`+
		`"generation":1,"ceremonies":["https://cyfr.run"]},"`+b+`":{"directory":"https://cyfr.run","generation":2}},"last":"`+a+`","generations":2}`), 0o600); err != nil {
		t.Fatal(err)
	}
	l := listOf(t, f)
	if l.Last != a || !sameRecord(l.Homes[a], ClientRecord{ClientID: "pcl_a", Generation: 1, Name: "CYFR", Admitted: true}) || l.Homes[b].Admitted ||
		l.Homes[b].Name != "CYFR 2" {
		t.Fatalf("read as %+v", l)
	}
	if err := f.Name(b, "Work"); err != nil {
		t.Fatal(err)
	}
	if raw, _ := os.ReadFile(string(f)); strings.Contains(string(raw), "directory") || strings.Contains(string(raw), "ceremonies") {
		t.Fatalf("written as %s", raw)
	}
}

// What this computer calls a CYFR: the first is CYFR and the next CYFR 2,
// each for as long as it is listed; the person's own name is this list's
// alone and frees the one it replaces; a folder's takes none.
func TestEachCYFRHasANameOfItsOwn(t *testing.T) {
	f := Homes(filepath.Join(t.TempDir(), "homes.json"))
	add := func(home string) {
		t.Helper()
		sel, err := f.Select(home, Typed)
		if err == nil {
			err = sel.Commit()
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	name := func(home string) string { return listOf(t, f).Homes[home].Name }
	// Added in this order, the second before the first by address.
	const z, a, m, box = "https://z.example.com", "https://a.example.com", "https://m.example.com", "http://localhost:4000"
	add(z)
	add(a)
	if name(z) != "CYFR" || name(a) != "CYFR 2" {
		t.Fatalf("named %q and %q", name(z), name(a))
	}
	if err := f.Name(z, "Work"); err != nil {
		t.Fatal(err)
	}
	add(m)
	if name(z) != "Work" || name(a) != "CYFR 2" || name(m) != "CYFR" {
		t.Fatalf("after a rename, named %q, %q and %q", name(z), name(a), name(m))
	}
	here, err := f.SelectLocal(box, "/home/ada/cyfr", "", Typed)
	if err == nil {
		err = here.Commit()
	}
	if err != nil || name(box) != "" {
		t.Fatalf("a folder's CYFR is named %q (%v)", name(box), err)
	}
}

// A fresh key of the account's keeps every CYFR, its link, its installation
// key and its name, and is admitted at each anew.
func TestReadmitKeepsTheCYFRsAndDropsTheirAdmissions(t *testing.T) {
	f := Homes(filepath.Join(t.TempDir(), "homes.json"))
	if err := f.Readmit(); err != nil {
		t.Fatal(err)
	}
	reach := linkOf(t, "")
	home := reach.Public().Address(reach.Port)
	key, _, _, err := f.Join(reach)
	if err != nil {
		t.Fatal(err)
	}
	sel, _ := f.Select(home, Typed)
	admit(t, sel, "pcl_a", `{"a":1}`)
	if err := f.Readmit(); err != nil {
		t.Fatal(err)
	}
	rec := listOf(t, f).Homes[home]
	if rec.ClientID != "" || len(rec.Certificate) != 0 || rec.Link != reach.String() || rec.InstallKey != key || rec.Name != "CYFR" {
		t.Fatalf("readmitted as %+v", rec)
	}
	// What the key before was admitted as is written by nothing late.
	admit(t, sel, "pcl_a", `{"a":2}`)
	if rec := listOf(t, f).Homes[home]; rec.ClientID != "" {
		t.Fatalf("a late renewal of the key before wrote %+v", rec)
	}
}

// A write that failed leaves the selection bound as it was: an admission
// the list's folder refused to save fails and says so, and its retry,
// once the folder takes it, is saved.
func TestAFailedWriteIsWrittenByItsRetry(t *testing.T) {
	if runtime.GOOS == "windows" || os.Geteuid() == 0 {
		t.Skip("the folder's mode refuses no write here")
	}
	const home = "https://a.example.com"
	dir := t.TempDir()
	f := Homes(filepath.Join(dir, "homes.json"))
	sel, err := f.Select(home, Typed)
	if err != nil {
		t.Fatal(err)
	}
	if err := sel.Commit(); err != nil {
		t.Fatal(err)
	}
	set := func() error {
		return sel.Update(func(c *ClientRecord) bool {
			c.ClientID, c.Certificate = "admitted", json.RawMessage(`{"expires_at":100}`)
			return true
		})
	}
	t.Cleanup(func() { os.Chmod(dir, 0o700) })
	if err := os.Chmod(dir, 0o500); err != nil {
		t.Fatal(err)
	}
	if set() == nil {
		t.Fatal("an admission the folder refused to save answered that it was saved")
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if got := listOf(t, f).Homes[home]; got.ClientID != "" {
		t.Fatalf("the refused admission is on disk: %+v", got)
	}
	if err := set(); err != nil {
		t.Fatal(err)
	}
	got := listOf(t, f).Homes[home]
	var cert struct {
		ExpiresAt int `json:"expires_at"`
	}
	if got.ClientID != "admitted" || json.Unmarshal(got.Certificate, &cert) != nil || cert.ExpiresAt != 100 {
		t.Fatalf("the retry saved %+v", got)
	}
}

// A list written before entries carried the mark of having been let in
// holds none: an entry of it that holds a client was let in, and keeps
// saying so once its client goes, by a forget after the CYFR no longer
// knew it or by the account's key changing, so that a refused invitation
// never takes it off the list.
func TestAnOlderListsEntryThatWasLetInStaysOnceItsClientGoes(t *testing.T) {
	const a = "https://a.example.com"
	for _, way := range []string{"forget", "readmit"} {
		f := Homes(filepath.Join(t.TempDir(), "homes.json"))
		sel, err := f.Select(a, Typed)
		if err != nil {
			t.Fatal(err)
		}
		if err := sel.Commit(); err != nil {
			t.Fatal(err)
		}
		admit(t, sel, "pcl_a", `{"a":1}`)
		raw, err := os.ReadFile(string(f))
		if err != nil {
			t.Fatal(err)
		}
		var doc map[string]any
		if err := json.Unmarshal(raw, &doc); err != nil {
			t.Fatal(err)
		}
		for _, e := range doc["homes"].(map[string]any) {
			delete(e.(map[string]any), "admitted")
		}
		older, err := json.Marshal(doc)
		if err != nil || strings.Contains(string(older), "admitted") {
			t.Fatalf("%s: the older file still carries the mark (%v)", way, err)
		}
		if err := os.WriteFile(string(f), older, 0o600); err != nil {
			t.Fatal(err)
		}
		switch way {
		case "forget":
			again, err := f.Select(a, Typed)
			if err != nil {
				t.Fatal(err)
			}
			if err := again.Update(func(c *ClientRecord) bool { c.ClientID, c.Certificate = "", nil; return true }); err != nil {
				t.Fatal(err)
			}
		case "readmit":
			if err := f.Readmit(); err != nil {
				t.Fatal(err)
			}
		}
		if rec := listOf(t, f).Homes[a]; rec.ClientID != "" || !rec.Admitted {
			t.Fatalf("%s: the entry reads %+v", way, rec)
		}
		row, err := f.Select(a, Typed)
		if err != nil {
			t.Fatal(err)
		}
		if err := row.Unlist(func() bool { return true }); err != nil {
			t.Fatal(err)
		}
		if _, held := listOf(t, f).Homes[a]; !held {
			t.Fatalf("%s: a CYFR that let this device in went from the list", way)
		}
	}
}
