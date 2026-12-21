// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/sha512"
	"encoding/base64"
	"errors"
	"fmt"
	"io/fs"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"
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
	p.Beside = &Beside{Name: "@stand/in", Pin: dir, Dir: ".local/share/cyfr/standin", Floor: [3]int{1, 1, 0}}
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
		if got := asked(t, p, home, "models"); got["reason"] != "Stand-in needs an update; choose Update on the Programs page." {
			t.Fatalf("%s: a listing says what is missing: %v", name, got)
		}
		if got := update(t, p, []string{"standin"}, home); got["t"] != "updated" || got["change"] != "unchanged" {
			t.Fatalf("%s: the update: %v", name, got)
		}
		if got := asked(t, p, home, "status"); got["program"] != "available" {
			t.Fatalf("%s: it is there after the update: %v", name, got)
		}
		ran, _ := os.ReadFile(filepath.Join(home, "npm-ran"))
		if !strings.HasPrefix(string(ran), "ci --omit=optional --omit=peer --ignore-scripts ") {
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

// A fetch that fails leaves the package that was there, nothing of its own,
// and the program as it was, and says so in a sentence.
func TestAFetchThatFailsLeavesWhatWasThere(t *testing.T) {
	broken := "mkdir -p node_modules/@stand/in; echo half > node_modules/@stand/in/package.json; exit 1"
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "2.1.337")
	updater(t, home, "true")
	if got := update(t, besided(t, fetches("1.1.0")), []string{"standin"}, home); got["t"] != "updated" {
		t.Fatalf("an older pin's: %v", got)
	}
	updater(t, home, `echo 9.9.9 > "$HOME/version"`)
	p := besided(t, broken)
	got := update(t, p, []string{"standin"}, home)
	want := map[string]any{"t": "refused", "id": "u1", "program": "available", "version": "2.1.337",
		"reason": "Stand-in couldn't finish updating. Try Update again."}
	if !reflect.DeepEqual(got, want) || !p.Beside.stands(home) {
		t.Fatalf("the one there stands, the program not updated: %v", got)
	}
	empty := scratchHome(t)
	put(t, empty, ".local/bin/standin", "2.1.337")
	updater(t, empty, "true")
	want["program"] = "outdated"
	if got := update(t, p, []string{"standin"}, empty); !reflect.DeepEqual(got, want) {
		t.Fatalf("none came: %v", got)
	}
	want = map[string]any{"t": "refused", "id": "u1", "program": "missing", "reason": "Stand-in couldn't finish installing. Try Install again."}
	if got := update(t, p, []string{"standin"}, scratchHome(t)); !reflect.DeepEqual(got, want) {
		t.Fatalf("nor was the program installed: %v", got)
	}
	for _, at := range []string{home, empty} {
		if _, err := os.Stat(filepath.Join(at, p.Beside.Dir+".new")); !os.IsNotExist(err) {
			t.Fatalf("something of the failed fetch is left: %v", err)
		}
	}
}

// An update stopped at any step leaves the old copy whole, the new one whole,
// or a row that needs an update: never a copy with a file gone that the row
// calls good.
func TestAnUpdateStoppedAtAnyStepLeavesAWholeCopyOrNone(t *testing.T) {
	module := "echo module > node_modules/@stand/in/in.js\n"
	setUp := func(t *testing.T) (Program, string, string) {
		p, home := besided(t, fetches("1.1.0")+module), scratchHome(t)
		put(t, home, ".local/bin/standin", "2.1.337")
		updater(t, home, "true")
		if got := update(t, p, []string{"standin"}, home); got["t"] != "updated" {
			t.Fatalf("the first copy: %v", got)
		}
		return p, home, filepath.Join(home, p.Beside.Dir)
	}
	holds := func(t *testing.T, p Program, home, version string) {
		t.Helper()
		raw, _ := os.ReadFile(p.Beside.Path(home, "package.json"))
		stands := asked(t, p, home, "status")["program"]
		if version == "" && stands == "outdated" {
			return
		}
		if _, err := os.Stat(p.Beside.Path(home, "in.js")); err != nil || stands != "available" || !strings.Contains(string(raw), version) {
			t.Fatalf("%s whole and in use, not %v with %s (%v)", version, stands, raw, err)
		}
	}
	failing := func(t *testing.T) Program { return besided(t, "exit 1") }
	t.Run("as it fetches", func(t *testing.T) {
		p, home, place := setUp(t)
		slow := besided(t, fetches("1.2.0")+"sleep 60")
		got := update(t, slow, []string{"standin"}, home, func(c *Conn) { c.UpdateWait = 500 * time.Millisecond })
		if got["t"] != "refused" || got["program"] != "available" {
			t.Fatalf("stopped at its bound: %v", got)
		}
		holds(t, p, home, "1.1.0")
		if _, err := os.Stat(place + ".new"); !os.IsNotExist(err) {
			t.Fatalf("the half fetched is gone: %v", err)
		}
	})
	t.Run("between its two moves", func(t *testing.T) {
		p, home, place := setUp(t)
		if err := os.Rename(place, place+".old"); err != nil {
			t.Fatal(err)
		}
		_ = os.MkdirAll(place+".new", 0o755)
		holds(t, p, home, "")
		// The next update puts the old one back before anything, so one that
		// fails too has it to keep.
		if got := update(t, failing(t), []string{"standin"}, home); got["t"] != "refused" || got["program"] != "available" {
			t.Fatalf("the old copy is back: %v", got)
		}
		holds(t, p, home, "1.1.0")
	})
	t.Run("before the old one is removed", func(t *testing.T) {
		p, home, place := setUp(t)
		if err := os.MkdirAll(filepath.Join(place+".old", "node_modules"), 0o755); err != nil {
			t.Fatal(err)
		}
		holds(t, p, home, "1.1.0")
		if got := update(t, besided(t, fetches("1.2.0")+module), []string{"standin"}, home); got["t"] != "updated" {
			t.Fatalf("the next one: %v", got)
		}
		holds(t, p, home, "1.2.0")
		for _, left := range []string{".old", ".new"} {
			if _, err := os.Stat(place + left); !os.IsNotExist(err) {
				t.Fatalf("%s is left: %v", left, err)
			}
		}
	})
	t.Run("a file cut, gone, or nothing that says which", func(t *testing.T) {
		p, home, place := setUp(t)
		for _, broken := range []func() error{
			func() error { return os.WriteFile(p.Beside.Path(home, "in.js"), []byte("mod"), 0o644) },
			func() error { return os.Remove(p.Beside.Path(home, "in.js")) },
			func() error {
				return errors.Join(p.Beside.Seal(place), os.Remove(filepath.Join(place, wholeFile)))
			},
		} {
			if err := broken(); err != nil {
				t.Fatal(err)
			}
			if stands := asked(t, p, home, "status")["program"]; stands != "outdated" {
				t.Fatalf("a copy not whole needs an update: %v", stands)
			}
		}
	})
}

// A row whose command is the person's own is updated by nobody, so it is
// told what to change first.
func TestAnotherCommandWithoutWhatItsDriverNeedsSaysWhatToChange(t *testing.T) {
	p, home := besided(t, fetches("1.2.0")), scratchHome(t)
	put(t, home, ".local/bin/npx", "2.1.337")
	_, got, _ := served(t, p, []string{"npx", "standin"}, home, `{"t":"models","id":"m1"}`+"\n")
	want := "In Programs, change the command to `cyfr-standin standin`, then choose Update."
	if len(got) != 1 || got[0]["reason"] != want {
		t.Fatalf("what to change: %v", got)
	}
}

// packed is @stand/in at `version` as a registry serves it.
func packed(t *testing.T, version, marker string) []byte {
	t.Helper()
	var b bytes.Buffer
	z := gzip.NewWriter(&b)
	w := tar.NewWriter(z)
	for name, text := range map[string]string{
		"package/package.json": `{"name":"@stand/in","version":"` + version + `","scripts":{"install":"touch $HOME/script-ran"}}`,
		"package/in.js":        marker,
	} {
		if err := w.WriteHeader(&tar.Header{Name: name, Mode: 0o644, Size: int64(len(text))}); err != nil {
			t.Fatal(err)
		}
		_, _ = w.Write([]byte(text))
	}
	_, _ = w.Close(), z.Close()
	return b.Bytes()
}

// The fetch is npm's own, held to the lock: from the address the lock names
// and no other, whatever registry the person's npm is set to, and of the
// bytes whose hash the lock holds. Others are refused, and nothing of them is
// left or run. It writes in the row's folder alone, in the package's place.
func TestTheFetchTakesTheLocksBytesFromTheLocksAddressAlone(t *testing.T) {
	real, err := exec.LookPath("npm")
	if err != nil {
		t.Skip("no npm here: the image proof of Claude Code's driver fetches with the image's own")
	}
	served := packed(t, "1.2.0", "SERVED-CANARY")
	var asked []string
	registry := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked = append(asked, r.URL.Path+" "+r.Header.Get("Authorization"))
		_, _ = w.Write(served)
	}))
	defer registry.Close()
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("the person's registry was asked %s", r.URL.Path)
		http.NotFound(w, r)
	}))
	defer other.Close()
	pinned := func(bytes []byte) string {
		sum := sha512.Sum512(bytes)
		return fmt.Sprintf(`{"name":"pin","lockfileVersion":3,"requires":true,"packages":{"":{"name":"pin","dependencies":{"@stand/in":"1.2.0"}},`+
			`"node_modules/@stand/in":{"version":"1.2.0","resolved":"%s/in.tgz","integrity":"sha512-%s","hasInstallScript":true}}}`,
			registry.URL, base64.StdEncoding.EncodeToString(sum[:]))
	}
	for name, c := range map[string]struct {
		lock, answer, marker string
	}{
		"the lock's bytes": {pinned(served), "updated", "SERVED-CANARY"},
		"other bytes":      {pinned([]byte("what was pinned")), "refused", "KEPT-CANARY"},
	} {
		asked = nil
		p := besided(t, "")
		npm = real
		for file, text := range map[string]string{"package.json": `{"name":"pin","dependencies":{"@stand/in":"1.2.0"}}`, "package-lock.json": c.lock} {
			if err := os.WriteFile(filepath.Join(p.Beside.Pin, file), []byte(text), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		home := scratchHome(t)
		t.Setenv("PATH", os.Getenv("PATH")+":"+filepath.Dir(real))
		t.Setenv("npm_config_registry", other.URL)
		npmrc := "registry=" + other.URL + "\n@stand:registry=" + other.URL + "\n" + strings.TrimPrefix(registry.URL, "http:") + "/:_authToken=TOKEN-CANARY\n"
		if err := os.WriteFile(filepath.Join(home, ".npmrc"), []byte(npmrc), 0o600); err != nil {
			t.Fatal(err)
		}
		put(t, home, ".local/bin/standin", "2.1.337")
		updater(t, home, "true")
		kept := p.Beside.Path(home, "")
		_ = os.MkdirAll(kept, 0o755)
		_ = os.WriteFile(filepath.Join(kept, "package.json"), []byte(`{"name":"@stand/in","version":"1.1.0"}`), 0o644)
		_ = os.WriteFile(filepath.Join(kept, "in.js"), []byte("KEPT-CANARY"), 0o644)
		if err := p.Beside.Seal(filepath.Join(home, p.Beside.Dir)); err != nil {
			t.Fatal(err)
		}
		if got := update(t, p, []string{"standin"}, home); got["t"] != c.answer {
			t.Fatalf("%s: %v", name, got)
		}
		if asked = slices.Compact(asked); len(asked) != 1 || asked[0] != "/in.tgz " {
			t.Fatalf("%s: the lock's address alone, with no token: %q", name, asked)
		}
		var marked []string
		_ = filepath.WalkDir(home, func(path string, d fs.DirEntry, err error) error {
			rel, _ := filepath.Rel(home, path)
			if err != nil || d.IsDir() {
				return err
			}
			if raw, _ := os.ReadFile(path); bytes.Contains(raw, []byte("-CANARY")) && rel != ".npmrc" {
				marked = append(marked, rel+" "+string(raw))
			}
			if !strings.HasPrefix(rel, p.Beside.Dir+"/node_modules/") && rel != p.Beside.Dir+"/package.json" && rel != p.Beside.Dir+"/package-lock.json" && rel != p.Beside.Dir+"/whole.json" &&
				rel != ".npmrc" && rel != "version" && rel != "updater" && rel != ".local/bin/standin" {
				t.Errorf("%s: the fetch left %s", name, rel)
			}
			return nil
		})
		if want := []string{p.Beside.Dir + "/node_modules/@stand/in/in.js " + c.marker}; !reflect.DeepEqual(marked, want) {
			t.Fatalf("%s: %q holds what it should, not %q", name, want, marked)
		}
	}
}
