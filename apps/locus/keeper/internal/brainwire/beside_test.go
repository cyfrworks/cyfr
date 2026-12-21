// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// besided is a stand-in program that needs a package beside it, whose pin
// names 1.2.0, and an npm that is the shell script `script`, run in the
// folder it fills.
func besided(t *testing.T, script string) Program {
	t.Helper()
	dir := t.TempDir()
	for name, text := range map[string]string{
		"package.json": "{}", "package-lock.json": `{"version":"1.2.0"}`, "npm": "#!/bin/sh\n" + script,
	} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	was := npm
	npm = filepath.Join(dir, "npm")
	t.Cleanup(func() { npm = was })
	p := program("standin", installerOf(".local/bin/standin"), []string{"update"}, [3]int{2, 0, 0})
	p.Beside = &Beside{Title: "Stand-in's SDK", Name: "@stand/in", Pin: dir, Dir: ".local/share/cyfr/standin", Floor: [3]int{1, 1, 0}}
	return p
}

// fetches is an npm that puts the package there, naming `version`.
func fetches(version string) string {
	return `printf '%s\n' "$*" > "$HOME/npm-ran"
grep -q 1.2.0 package-lock.json || exit 9
mkdir -p node_modules/@stand/in && echo '{"name":"@stand/in","version":"` + version + `"}' > node_modules/@stand/in/package.json
`
}

// A program whose driver's package is not in the folder, or is one below
// its floor or another's, needs an update as one below its own floor does:
// its start ends outdated and runs nothing, and its update brings both.
func TestAProgramWithoutWhatItsDriverNeedsIsUpdated(t *testing.T) {
	p := besided(t, fetches("1.2.0"))
	for name, there := range map[string]string{
		"none":          "",
		"an older one":  `{"name":"@stand/in","version":"1.0.9"}`,
		"another's":     `{"name":"@else/where","version":"1.2.0"}`,
		"no version":    `{"name":"@stand/in"}`,
		"not a package": `<html>`,
	} {
		home := scratchHome(t)
		put(t, home, ".local/bin/standin", "2.1.337")
		updater(t, home, "true")
		if there != "" {
			at := p.Beside.Path(home, "package.json")
			_ = os.MkdirAll(filepath.Dir(at), 0o755)
			if err := os.WriteFile(at, []byte(there), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		if got := asked(t, p, home, "status"); got["program"] != "outdated" || got["version"] != "2.1.337" || !reflect.DeepEqual(got["offers"], []any{"update"}) {
			t.Fatalf("%s: it needs an update: %v", name, got)
		}
		status, got, d := served(t, p, []string{"standin"}, home, `{"t":"start","gen":1,"config":{}}`+"\n")
		if status != 1 || len(got) != 1 || got[0]["why"] != "outdated" || len(d.got) != 0 {
			t.Fatalf("%s: a start ends outdated and the driver never sees it: %d %v %v", name, status, got, d.got)
		}
		if got := asked(t, p, home, "models"); got["reason"] != "Stand-in needs Stand-in's SDK, which its update fetches; update it on the Programs page." {
			t.Fatalf("%s: a listing says what is missing: %v", name, got)
		}
		if got := update(t, p, []string{"standin"}, home); got["t"] != "updated" || got["change"] != "unchanged" {
			t.Fatalf("%s: the update: %v", name, got)
		}
		if got := asked(t, p, home, "status"); got["program"] != "available" {
			t.Fatalf("%s: it is there after the update: %v", name, got)
		}
		ran, _ := os.ReadFile(filepath.Join(home, "npm-ran"))
		if string(ran) != "ci --omit=optional --omit=peer --ignore-scripts --no-audit --no-fund\n" {
			t.Fatalf("%s: the pin's own install, no script of it run: %q", name, ran)
		}
	}
}

// An install brings both, and nothing but an install and an update fetches.
func TestAnInstallBringsWhatTheDriverNeeds(t *testing.T) {
	p, home := besided(t, fetches("1.2.0")), scratchHome(t)
	if err := os.WriteFile(filepath.Join(home, "version"), []byte("2.1.337"), 0o644); err != nil {
		t.Fatal(err)
	}
	if got := asked(t, p, home, "status"); got["program"] != "missing" {
		t.Fatalf("not there yet: %v", got)
	}
	if _, err := os.Stat(filepath.Join(home, "npm-ran")); !os.IsNotExist(err) {
		t.Fatalf("a status fetches nothing: %v", err)
	}
	if got := update(t, p, []string{"standin"}, home); got["t"] != "updated" || got["change"] != "installed" {
		t.Fatalf("installed: %v", got)
	}
	if got := asked(t, p, home, "status"); got["program"] != "available" {
		t.Fatalf("both are there: %v", got)
	}
}

// A fetch that fails, bytes that are not the pin's among them, leaves the
// package that was there and says what to press.
func TestAFetchThatFailsLeavesWhatWasThere(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "2.1.337")
	updater(t, home, "true")
	if got := update(t, besided(t, fetches("1.1.0")), []string{"standin"}, home); got["t"] != "updated" {
		t.Fatalf("an older pin's: %v", got)
	}
	got := update(t, besided(t, "mkdir -p node_modules/@stand/in; echo 'npm error code EINTEGRITY' >&2; exit 1"), []string{"standin"}, home)
	if got["t"] != "refused" || got["program"] != "available" || got["version"] != "2.1.337" ||
		!strings.HasPrefix(got["reason"].(string), "Stand-in's update of Stand-in's SDK did not finish. ") {
		t.Fatalf("the fetch failed and the one there stands: %v", got)
	}
	empty := scratchHome(t)
	put(t, empty, ".local/bin/standin", "2.1.337")
	updater(t, empty, "true")
	if got := update(t, besided(t, "exit 1"), []string{"standin"}, empty); got["t"] != "refused" || got["program"] != "outdated" {
		t.Fatalf("none came: %v", got)
	}
}

// A row whose command is the person's own is updated by nobody, so it is
// told what to change first.
func TestAnotherCommandWithoutWhatItsDriverNeedsSaysWhatToChange(t *testing.T) {
	p, home := besided(t, fetches("1.2.0")), scratchHome(t)
	put(t, home, ".local/bin/npx", "2.1.337")
	_, got, _ := served(t, p, []string{"npx", "standin"}, home, `{"t":"models","id":"m1"}`+"\n")
	want := "Stand-in needs Stand-in's SDK, which its update fetches; edit this row's command to `cyfr-standin standin`, then update it."
	if len(got) != 1 || got[0]["reason"] != want {
		t.Fatalf("what to change: %v", got)
	}
}
