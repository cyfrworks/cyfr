// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

// asked serves one command and answers the driver's one answer.
func asked(t *testing.T, p Program, home, command string, set ...func(*Conn)) map[string]any {
	t.Helper()
	_, got, _ := served(t, p, []string{"standin"}, home, `{"t":"`+command+`","id":"q1"}`+"\n", set...)
	if len(got) != 1 {
		t.Fatalf("one answer to %s: %v", command, got)
	}
	return got[0]
}

func saying(account Account, err error) func(*Probe) (Account, error) {
	return func(*Probe) (Account, error) { return account, err }
}

// How the program stands is read from the file and the version command
// alone: only a file that is not there is missing.
func TestAStatusSaysHowTheProgramStands(t *testing.T) {
	account := saying(Account{Standing: SignedIn}, nil)
	for _, c := range []struct {
		name  string
		make  func(home string)
		wants map[string]any
	}{
		{"absent", func(string) {}, map[string]any{"program": "missing"}},
		{"a link to nothing", func(home string) {
			_ = os.MkdirAll(filepath.Join(home, ".local", "bin"), 0o755)
			_ = os.Symlink(filepath.Join(home, "gone"), filepath.Join(home, ".local", "bin", "standin"))
		}, map[string]any{"program": "missing"}},
		{"a link to itself", func(home string) {
			_ = os.MkdirAll(filepath.Join(home, ".local", "bin"), 0o755)
			_ = os.Symlink("standin", filepath.Join(home, ".local", "bin", "standin"))
		}, map[string]any{"program": "blocked"}},
		{"a folder that may not be searched", func(home string) {
			put(t, home, ".local/bin/standin", "2.1.337")
			_ = os.Chmod(filepath.Join(home, ".local", "bin"), 0)
		}, map[string]any{"program": "blocked"}},
		{"a file that may not be run", func(home string) {
			put(t, home, ".local/bin/standin", "2.1.337")
			_ = os.Chmod(filepath.Join(home, ".local", "bin", "standin"), 0o644)
		}, map[string]any{"program": "blocked"}},
		{"a file no kernel runs", func(home string) {
			put(t, home, ".local/bin/standin", "2.1.337")
			_ = os.WriteFile(filepath.Join(home, ".local", "bin", "standin"), []byte("\x7fELF nothing"), 0o755)
		}, map[string]any{"program": "blocked"}},
		{"too old", func(home string) { put(t, home, ".local/bin/standin", "2.1.0") },
			map[string]any{"program": "outdated", "version": "2.1.0"}},
		{"no version it reads", func(home string) { put(t, home, ".local/bin/standin", "Update available: 9.9.9") },
			map[string]any{"program": "unknown"}},
		{"at its floor", func(home string) { put(t, home, ".local/bin/standin", "2.1.318") },
			map[string]any{"program": "available", "version": "2.1.318", "account": "signed_in"}},
	} {
		t.Run(c.name, func(t *testing.T) {
			if c.name == "a folder that may not be searched" && os.Geteuid() == 0 {
				t.Skip("root reads a folder of mode 000; \"a link to itself\" holds a look that failed for every user")
			}
			home := scratchHome(t)
			c.make(home)
			t.Cleanup(func() { _ = os.Chmod(filepath.Join(home, ".local", "bin"), 0o755) })
			p := program("standin", "exit 1", nil, [3]int{2, 1, 318})
			p.Account = account
			c.wants["t"], c.wants["id"], c.wants["offers"] = "status", "q1", []any{}
			if c.wants["program"] == "missing" {
				c.wants["offers"] = []any{"install"}
			}
			if got := asked(t, p, home, "status"); !reflect.DeepEqual(got, c.wants) {
				t.Fatalf("%v, not %v", got, c.wants)
			}
			if _, err := os.Stat(filepath.Join(home, "ran")); !os.IsNotExist(err) {
				t.Fatalf("the program was run for its version alone: %v", err)
			}
		})
	}
}

// What the account hook answers is the status's, a plan beside an account
// alone and connections beside a key; a program with no hook has no way to
// say, and one that did not answer leaves the account out.
func TestAStatusSaysWhatTheProgramSaysOfItsAccount(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "2.1.337")
	for _, c := range []struct {
		hook  func(*Probe) (Account, error)
		wants map[string]any
	}{
		{nil, map[string]any{"account": "unknown"}},
		{saying(Account{Standing: SignedOut}, nil), map[string]any{"account": "signed_out"}},
		{saying(Account{Standing: NotNeeded}, nil), map[string]any{"account": "not_needed"}},
		{saying(Account{Standing: SignedIn, Plan: "max"}, nil), map[string]any{"account": "signed_in", "plan": "max"}},
		{saying(Account{Standing: SignedIn, Plan: "person@example.com"}, nil), map[string]any{"account": "signed_in"}},
		{saying(Account{Standing: KeySet, Plan: "max", Connections: []string{"OpenAI", ""}}, nil), map[string]any{"account": "key", "connections": []any{"OpenAI"}}},
		{saying(Account{}, errors.New("it broke")), map[string]any{}},
	} {
		p := program("standin", "", nil, [3]int{1, 0, 0})
		p.Account = c.hook
		c.wants["t"], c.wants["id"], c.wants["offers"], c.wants["program"], c.wants["version"] = "status", "q1", []any{}, "available", "2.1.337"
		if got := asked(t, p, home, "status"); !reflect.DeepEqual(got, c.wants) {
			t.Errorf("%v, not %v", got, c.wants)
		}
	}
}

// What the driver does with the program is offered by how it stands: one
// that is missing is installed and never updated, and one that cannot be run
// or names no version is neither. What it does not offer it refuses,
// running nothing.
func TestAStatusOffersWhatTheDriverDoes(t *testing.T) {
	p := program("standin", "exit 1", []string{"update"}, [3]int{2, 1, 318})
	for version, offers := range map[string][]any{
		"2.1.337": {"update"}, "2.1.0": {"update"}, "none": {}, "blocked": {}, "": {"install"},
	} {
		home := scratchHome(t)
		if version != "" {
			put(t, home, ".local/bin/standin", version)
		}
		if version == "blocked" {
			_ = os.Chmod(filepath.Join(home, ".local", "bin", "standin"), 0o644)
		}
		if got := asked(t, p, home, "status"); !reflect.DeepEqual(got["offers"], offers) {
			t.Errorf("%q offers %v, not %v", version, got["offers"], offers)
		}
	}
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "2.1.337")
	p = program("standin", "", nil, [3]int{1, 0, 0})
	if got := asked(t, p, home, "status"); !reflect.DeepEqual(got["offers"], []any{}) {
		t.Fatalf("neither is offered: %v", got)
	}
	if got := asked(t, p, home, "update"); got["reason"] != "Stand-in has no documented way to be updated, so CYFR does not offer it." || got["program"] != "available" {
		t.Fatalf("an update not offered: %v", got)
	}
	if _, err := os.Stat(filepath.Join(home, "ran")); !os.IsNotExist(err) {
		t.Fatalf("nothing ran: %v", err)
	}
	// A row that runs it another way is not the installer's to update.
	put(t, home, ".local/bin/npx", "2.1.337")
	_, got, _ := served(t, program("standin", "", []string{"update"}, [3]int{1, 0, 0}), []string{"npx", "standin"}, home, `{"t":"status","id":"q1"}`+"\n")
	if len(got) != 1 || !reflect.DeepEqual(got[0]["offers"], []any{}) {
		t.Fatalf("no update of a row CYFR did not install: %v", got)
	}
}

// A look that failed is no word that the program is not there: nothing is
// installed over it.
func TestAProgramThatCannotBeLookedUpIsNeverInstalledOver(t *testing.T) {
	home := scratchHome(t)
	_ = os.MkdirAll(filepath.Join(home, ".local", "bin"), 0o755)
	_ = os.Symlink("standin", filepath.Join(home, ".local", "bin", "standin"))
	p := program("standin", `touch "$HOME/installed"`, []string{"update"}, [3]int{1, 0, 0})
	if got := asked(t, p, home, "update"); got["t"] != "refused" || got["program"] != "blocked" || got["reason"] != "Stand-in is in its folder and cannot be run. Reset its folder, then install it again." {
		t.Fatalf("refused: %v", got)
	}
	if _, err := os.Stat(filepath.Join(home, "installed")); !os.IsNotExist(err) {
		t.Fatalf("no installer ran: %v", err)
	}
}

// A status is over at its bound, and at its driver's end, whichever of its
// two reads hangs, and leaves no process.
func TestAStatusEndsAtItsBoundAndLeavesNoProcess(t *testing.T) {
	soon := func(c *Conn) { c.StatusWait = 300 * time.Millisecond }
	home := scratchHome(t)
	putHanging(t, home)
	if got := asked(t, program("standin", "", nil, [3]int{1, 0, 0}), home, "status", soon); got["program"] != "unknown" || got["account"] != nil {
		t.Fatalf("a program that never names its version: %v", got)
	}
	if alive(t, home) {
		t.Fatal("the version read's group was killed")
	}
	home = scratchHome(t)
	putScript(t, home, `case "$1" in --version) echo 2.1.337 ;; *) `+strings.TrimSuffix(lingering, "\n")+` ;; esac`)
	p := program("standin", "", nil, [3]int{1, 0, 0})
	p.Account = func(p *Probe) (Account, error) {
		_, err := p.Run("auth", "status")
		return Account{}, err
	}
	if got := asked(t, p, home, "status", soon); got["program"] != "available" || got["version"] != "2.1.337" || got["account"] != nil {
		t.Fatalf("a program that never says its account did not answer that: %v", got)
	}
	if alive(t, home) {
		t.Fatal("the account read's group was killed")
	}
	_ = os.Remove(filepath.Join(home, "child"))
	d := serveLive(t, p, []string{"standin"}, home)
	if _, err := fmt.Fprintln(d.in, `{"t":"status","id":"q1"}`); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(10 * time.Millisecond) { // sleep-ok: a bounded poll for the stand-in's own file
		if _, err := os.Stat(filepath.Join(home, "child")); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the account read never started")
		}
	}
	if status := d.end(); status != 0 {
		t.Fatalf("the driver ends well: %d", status)
	}
	if e, more := <-d.events; more {
		t.Fatalf("a status whose driver ends is not answered: %v", e)
	}
	if alive(t, home) {
		t.Fatal("the account read's group ended with the driver")
	}
}

// A listing of a program that is gone, or cannot be run, says so of the
// program beside its words.
func TestAListingOfAProgramThatIsNotThereSaysHowItStands(t *testing.T) {
	home := scratchHome(t)
	p := program("standin", "", nil, [3]int{1, 0, 0})
	if got := serveLive(t, p, []string{"standin"}, home).ask(`{"t":"models","id":"m1"}`); got["program"] != "missing" || got["reason"] != "Stand-in is not installed." {
		t.Fatalf("a missing program: %v", got)
	}
	putScript(t, home, "exit 1")
	if err := os.Chmod(filepath.Join(home, ".local", "bin", "standin"), 0o644); err != nil {
		t.Fatal(err)
	}
	if got := serveLive(t, p, []string{"standin"}, home).ask(`{"t":"models","id":"m2"}`); got["program"] != "blocked" || got["reason"] != "Stand-in is in its folder and cannot be run." {
		t.Fatalf("a program that cannot be run: %v", got)
	}
}
