// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
)

// `cyfr update` replaces Caddyfile as it does docker-compose.yml: the release's own
// without a word, one the person changed only once they have seen where and said
// yes, the one before in the snapshot; and a switch that fails puts it back.
func TestUpdateRefreshesCaddyfileAndAsksOnEdits(t *testing.T) {
	const (
		oldCaddy = "{\n\temail {$CADDY_ACME_EMAIL}\n}\n{$CYFR_HOST} {\n\theader Strict-Transport-Security \"max-age=31536000\"\n\treverse_proxy unix//run/cyfr-edge/edge.sock\n}\n"
		newCaddy = "{\n\temail {$CADDY_ACME_EMAIL}\n}\n{$CYFR_HOST} {\n\theader Strict-Transport-Security \"max-age=63072000; includeSubDomains\"\n\treverse_proxy unix//run/cyfr-edge/edge.sock\n}\n"
		edited   = "{\n\temail {$CADDY_ACME_EMAIL}\n}\n{$CYFR_HOST} {\n\theader Strict-Transport-Security \"max-age=31536000\"\n\theader X-Custom-Header \"mine\"\n\treverse_proxy unix//run/cyfr-edge/edge.sock\n}\n"
	)

	t.Run("unmodified Caddyfile is refreshed and old kept in snapshot", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		s.edit("Caddyfile", oldCaddy)
		s.chmod("Caddyfile", 0o644)
		askWith(t, false, strings.NewReader(""))
		out, err := s.run(context.Background())
		if err != nil {
			t.Fatalf("update failed: %v\n%s", err, out)
		}
		if got := read(t, filepath.Join(s.project, "Caddyfile")); got != newCaddy {
			t.Errorf("Caddyfile after update = %q, want %q", got, newCaddy)
		}
		if held := read(t, filepath.Join(s.snapshotDir(), "Caddyfile")); held != oldCaddy {
			t.Errorf("snapshot Caddyfile = %q, want %q", held, oldCaddy)
		}
		if runtime.GOOS != "windows" {
			if info, err := os.Stat(filepath.Join(s.project, "Caddyfile")); err != nil || info.Mode().Perm() != 0o644 {
				t.Errorf("Caddyfile mode = %v (%v), want 0644", info, err)
			}
		}
	})

	t.Run("edited Caddyfile refuses without terminal even with --yes", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		s.edit("Caddyfile", edited)
		askWith(t, false, strings.NewReader(""))
		out, err := s.run(context.Background())
		if err == nil || !strings.Contains(err.Error(), "Caddyfile") || !strings.Contains(err.Error(), "--yes does not answer this question") {
			t.Fatalf("update answered %v, want Caddyfile unasked refusal\n%s", err, out)
		}
		if !strings.Contains(out, "\n  + line 6: header\n") || strings.Contains(out, "mine") {
			t.Errorf("the update does not say which line differs, or says what a person set in it:\n%s", out)
		}
		s.nothingStopped()
		s.noBackups()
		if got := read(t, filepath.Join(s.project, "Caddyfile")); got != edited {
			t.Errorf("refused update modified Caddyfile: %q", got)
		}
	})

	t.Run("edited Caddyfile is replaced on yes and old kept in snapshot", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		s.edit("Caddyfile", edited)
		askWith(t, true, strings.NewReader("yes\n"))
		out, err := s.run(context.Background())
		if err != nil {
			t.Fatalf("accepted update failed: %v\n%s", err, out)
		}
		if !strings.Contains(out, "Replace Caddyfile with release 0.9.0's and update this CYFR? (yes/no)") {
			t.Errorf("prompt did not name Caddyfile:\n%s", out)
		}
		if got := read(t, filepath.Join(s.project, "Caddyfile")); got != newCaddy {
			t.Errorf("Caddyfile after accepted update = %q, want %q", got, newCaddy)
		}
		if held := read(t, filepath.Join(s.snapshotDir(), "Caddyfile")); held != edited {
			t.Errorf("snapshot Caddyfile = %q, want %q", held, edited)
		}
	})

	t.Run("failed switch after Caddyfile replacement reverts Caddyfile from snapshot", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		s.edit("Caddyfile", oldCaddy)
		// Cause switchCompose to fail after writeScaffold/switchCaddyfile by
		// modifying docker-compose.yml during the offline read.
		s.answer("eval.edit", "\n# changed during update\n")
		askWith(t, false, strings.NewReader(""))
		out, err := s.run(context.Background())
		if err == nil {
			t.Fatalf("expected switchCompose failure, got nil\n%s", out)
		}
		if got := read(t, filepath.Join(s.project, "Caddyfile")); got != oldCaddy {
			t.Errorf("Caddyfile after failed switch = %q, want reverted %q", got, oldCaddy)
		}
	})

	t.Run("none of the person's own text is shown", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		s.edit("Caddyfile", "private.example.test {\n\t#hunter2\n\tbasic_auth {\n\t\talice $2a$14$hash\n\t}\n\ttls\tme@example.test\n\timport secrets/*\n}\n")
		askWith(t, true, strings.NewReader("no\n"))
		var out bytes.Buffer
		if err := runHomeUpdate(context.Background(), &out, &out, updateOptions{yes: true}); err != nil {
			t.Fatalf("the declined update answered %v\n%s", err, out.String())
		}
		for _, line := range []string{"+ line 1\n", "+ line 2\n", "+ line 3: basic_auth\n", "+ line 4\n", "+ line 6\n", "+ line 7: import\n"} {
			if !strings.Contains(out.String(), "\n  "+line) {
				t.Errorf("the offer does not say %q:\n%s", line, out.String())
			}
		}
		for _, own := range []string{"private", "example", "hunter2", "alice", "$2a", "secrets"} {
			if strings.Contains(out.String(), own) {
				t.Errorf("the offer says %q:\n%s", own, out.String())
			}
		}
		s.nothingStopped()
	})

	t.Run("a release that shipped none", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": "", "0.9.0": newCaddy}
		askWith(t, false, strings.NewReader(""))
		out, err := s.run(context.Background())
		if err == nil || !strings.Contains(err.Error(), "Caddyfile is not the file release 0.8.0 shipped") || !strings.Contains(out, "Release 0.8.0 shipped no Caddyfile, so cyfr update cannot tell whose the one here is.") {
			t.Fatalf("the update answered %v\n%s", err, out)
		}
		s.nothingStopped()
	})

	t.Run("a release that ships none", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.9.0": ""}
		askWith(t, false, strings.NewReader(""))
		out, err := s.run(context.Background())
		if err == nil || !strings.Contains(err.Error(), "Release 0.9.0's scaffold carries no Caddyfile; the running stack was not touched") {
			t.Fatalf("the update answered %v\n%s", err, out)
		}
		s.nothingStopped()
		s.noBackups()
	})

	// What is there as the switch begins decides, not what was there before.
	for name, c := range map[string]struct {
		before string // "" for none
		during func(s *updateScenario)
		mode   os.FileMode
	}{
		"made while the update ran":             {"", func(s *updateScenario) { s.edit("Caddyfile", edited) }, 0o644},
		"edited while the update ran":           {oldCaddy, func(s *updateScenario) { s.edit("Caddyfile", edited) }, 0o644},
		"edited to the release's own meanwhile": {oldCaddy, func(s *updateScenario) { s.edit("Caddyfile", newCaddy) }, 0o644},
		"shut while the update ran": {newCaddy, func(s *updateScenario) {
			s.edit("Caddyfile", newCaddy)
			s.chmod("Caddyfile", 0o600)
		}, 0o600},
	} {
		t.Run(name, func(t *testing.T) {
			if runtime.GOOS == "windows" {
				t.Skip("Windows has no such permissions")
			}
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
			if s.lose("Caddyfile"); c.before != "" {
				s.caddyfiles["0.8.0"] = c.before
				s.edit("Caddyfile", c.before)
				s.chmod("Caddyfile", 0o644)
			}
			var theirs string
			s.onScaffold = func() {
				c.during(s)
				s.chmod("Caddyfile", c.mode)
				theirs = read(t, "Caddyfile")
			}
			askWith(t, false, strings.NewReader(""))
			out, err := s.run(context.Background())
			if err == nil || !strings.Contains(err.Error(), "Caddyfile changed while cyfr update ran") {
				t.Fatalf("the update answered %v\n%s", err, out)
			}
			if got := read(t, "Caddyfile"); got != theirs || s.mode("Caddyfile") != c.mode {
				t.Errorf("Caddyfile is %o and holds %q, want it as the person left it", s.mode("Caddyfile"), got)
			}
			if !s.hasCall("ENGINE start") {
				t.Error("the old stack was not started again")
			}
		})
	}

	// Only the written record of an update that put it there lets a restore take a
	// Caddyfile away, and only while it is as that update left it.
	t.Run("a restore leaves any other", func(t *testing.T) {
		refused := func(t *testing.T, r *restoreScenario) {
			t.Helper()
			before := treeOf(t, r.project)
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), "CYFR's folder holds Caddyfile and the snapshot has none") {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
			r.nothingStopped()
			if after := treeOf(t, r.project); !maps.Equal(before, after) {
				t.Errorf("the refused restore changed CYFR's folder")
			}
		}
		t.Run("one made before the switch, of the release's bytes", func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.lose("Caddyfile")
			s.edit(databaseAt, sqliteBytes)
			s.answer("eval.db", databaseAt)
			s.onScaffold = func() { s.edit("Caddyfile", theCaddyfile); s.chmod("Caddyfile", 0o644) }
			askWith(t, false, strings.NewReader(""))
			if out, err := s.run(context.Background()); err == nil || !strings.Contains(err.Error(), "Caddyfile changed while cyfr update ran") {
				t.Fatalf("the update answered %v\n%s", err, out)
			}
			r := &restoreScenario{updateScenario: s, dir: s.snapshotDir()}
			for name, content := range map[string]string{"docker": restoreFakeDocker, "log": ""} {
				if err := os.WriteFile(filepath.Join(s.fake, name), []byte(content), 0o755); err != nil {
					t.Fatal(err)
				}
			}
			refused(t, r)
		})
		record := func(r *restoreScenario, change func(laid map[string]string)) {
			at := filepath.Join(r.dir, laidRecord)
			laid := map[string]string{}
			if err := json.Unmarshal([]byte(read(t, at)), &laid); err != nil {
				t.Fatal(err)
			}
			change(laid)
			data, err := json.Marshal(laid)
			if err == nil {
				err = os.WriteFile(at, data, 0o600)
			}
			if err != nil {
				t.Fatal(err)
			}
		}
		for name, change := range map[string]func(r *restoreScenario){
			"its permissions changed": func(r *restoreScenario) {
				if runtime.GOOS == "windows" {
					t.Skip("Windows has no such permissions")
				}
				r.chmod("Caddyfile", 0o600)
			},
			"its bytes changed": func(r *restoreScenario) { r.edit("Caddyfile", edited) },
			"a link to one like it": func(r *restoreScenario) {
				if err := errors.Join(os.Rename("Caddyfile", "mine"), os.Symlink("mine", "Caddyfile")); err != nil {
					t.Fatal(err)
				}
			},
			"no record": func(r *restoreScenario) {
				if err := os.Remove(filepath.Join(r.dir, laidRecord)); err != nil {
					t.Fatal(err)
				}
			},
			"a record cut short": func(r *restoreScenario) {
				if err := os.Truncate(filepath.Join(r.dir, laidRecord), 20); err != nil {
					t.Fatal(err)
				}
			},
			"a record and another after it": func(r *restoreScenario) {
				at := filepath.Join(r.dir, laidRecord)
				if err := os.WriteFile(at, []byte(read(t, at)+read(t, at)), 0o600); err != nil {
					t.Fatal(err)
				}
			},
			"a record and more after it": func(r *restoreScenario) {
				at := filepath.Join(r.dir, laidRecord)
				if err := os.WriteFile(at, []byte(read(t, at)+"}"), 0o600); err != nil {
					t.Fatal(err)
				}
			},
			"another folder's record": func(r *restoreScenario) { record(r, func(laid map[string]string) { laid["folder"] = "/elsewhere" }) },
			"another list's record":   func(r *restoreScenario) { record(r, func(laid map[string]string) { laid["list"] = "D:P(A;;FA;;;WD)" }) },
		} {
			t.Run(name, func(t *testing.T) {
				r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.lose("Caddyfile") })
				change(r)
				refused(t, r)
			})
		}
		// No other file is ever one an update put there.
		t.Run("another file", func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.lose("Caddyfile") })
			r.edit(".env.locus", theCaddyfile)
			r.chmod(".env.locus", r.mode("Caddyfile"))
			if out, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "CYFR's folder holds .env.locus and the snapshot has none") {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
		})
		// It is looked at again as it is taken away.
		t.Run("changed after the stop", func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.lose("Caddyfile") })
			snap, err := readSnapshot(r.dir)
			if err != nil {
				t.Fatal(err)
			}
			files, err := snap.folderFiles()
			if err != nil {
				t.Fatal(err)
			}
			r.edit("Caddyfile", edited)
			i := slices.IndexFunc(files, func(f folderFile) bool { return f.name == "Caddyfile" })
			if i < 0 {
				t.Fatal("it is not to be taken away")
			}
			if made, err := files[i].put(); made || err == nil || read(t, "Caddyfile") != edited {
				t.Errorf("one changed since goes: %q", read(t, "Caddyfile"))
			}
		})
	})

	t.Run("one that cannot be checked stays, and is said", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.lose("Caddyfile")
		snapshot := t.TempDir()
		u := &updater{command: "update", version: testVersion, out: io.Discard, snapshot: snapshot, scaffold: fakeScaffold{s, testVersion}, caddy: folderFile{name: caddyfile, linked: true, gone: true}}
		if err := u.switchCaddyfile(); err != nil || !fileExists(filepath.Join(snapshot, laidRecord)) {
			t.Fatalf("the switch answered %v, and its record is there: %t", err, fileExists(filepath.Join(snapshot, laidRecord)))
		}
		if err := errors.Join(os.Rename("Caddyfile", "aside"), os.Mkdir("Caddyfile", 0o755)); err != nil {
			t.Fatal(err)
		}
		if err := u.putCaddyfileBack(); err == nil || !strings.Contains(err.Error(), "could not be taken back: Caddyfile is not a file") || !fileExists("Caddyfile") || !fileExists(filepath.Join(snapshot, laidRecord)) {
			t.Errorf("it answered %v, with the record there: %t", err, fileExists(filepath.Join(snapshot, laidRecord)))
		}
		if err := errors.Join(os.Remove("Caddyfile"), os.Rename("aside", "Caddyfile")); err != nil {
			t.Fatal(err)
		}
		if err := u.putCaddyfileBack(); err != nil || fileExists("Caddyfile") || fileExists(filepath.Join(snapshot, laidRecord)) {
			t.Errorf("taken back it answered %v, with the file there: %t, and its record: %t", err, fileExists("Caddyfile"), fileExists(filepath.Join(snapshot, laidRecord)))
		}
	})

	t.Run("changed once the switch was through", func(t *testing.T) {
		for name, since := range map[string]func(s *updateScenario){
			"edited":         func(s *updateScenario) { s.edit("Caddyfile", edited) },
			"shut":           func(s *updateScenario) { s.chmod("Caddyfile", 0o600) },
			"gone":           func(s *updateScenario) { s.lose("Caddyfile") },
			"as it was left": func(*updateScenario) {},
		} {
			if name == "shut" && runtime.GOOS == "windows" {
				continue
			}
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.edit("Caddyfile", oldCaddy)
			s.chmod("Caddyfile", 0o644)
			u := &updater{command: "update", version: testVersion, out: io.Discard, scaffold: fakeScaffold{s, testVersion}}
			var err error
			if u.caddy, err = (folderFile{name: caddyfile, linked: true}).read(); err == nil {
				err = u.switchCaddyfile()
			}
			if err != nil || read(t, "Caddyfile") != theCaddyfile {
				t.Fatalf("the switch answered %v, and Caddyfile holds %q", err, read(t, "Caddyfile"))
			}
			since(s)
			want, _ := u.caddy.read()
			if name == "as it was left" {
				want = u.caddy
			}
			if err := u.putCaddyfileBack(); err != nil {
				t.Fatal(err)
			}
			if now, err := u.caddy.read(); err != nil || !want.is(now) {
				t.Errorf("%s: Caddyfile is %o and holds %q (%v), want %o and %q", name, now.mode, now.data, err, want.mode, want.data)
			}
		}
	})

	t.Run("where there was none it is laid, and gone with a switch that fails", func(t *testing.T) {
		for _, fails := range []bool{false, true} {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.lose("Caddyfile")
			if fails {
				s.answer("eval.edit", "\n# changed during update\n")
			}
			askWith(t, false, strings.NewReader(""))
			out, err := s.run(context.Background())
			if (err != nil) != fails {
				t.Fatalf("the update answered %v\n%s", err, out)
			}
			if got, want := read(t, "Caddyfile"), map[bool]string{false: theCaddyfile, true: "<absent>"}[fails]; got != want {
				t.Errorf("fails %t: Caddyfile holds %q, want %q", fails, got, want)
			}
		}
	})

	// The command a failed update prints puts everything back: the Caddyfile it
	// laid goes, unless the person has changed it, which is said.
	t.Run("a restore takes away the one an update laid", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.lose("Caddyfile") })
		if got := read(t, "Caddyfile"); got != theCaddyfile {
			t.Fatalf("the update laid %q", got)
		}
		r.edit("Caddyfile", edited)
		if out, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "CYFR's folder holds Caddyfile and the snapshot has none") {
			t.Fatalf("cyfr restore answered %v\n%s", err, out)
		}
		r.nothingStopped()
		r.edit("Caddyfile", theCaddyfile)
		r.liveElsewhere()
		if out, err := r.restore(true); err == nil || read(t, "Caddyfile") != theCaddyfile {
			t.Fatalf("a refused restore answered %v, and Caddyfile holds %q\n%s", err, read(t, "Caddyfile"), out)
		}
		r.answer("eval.out", `CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[]}`+"\n")
		if out, err := r.restore(true); err != nil || fileExists("Caddyfile") {
			t.Fatalf("cyfr restore answered %v, and Caddyfile is there: %t\n%s", err, fileExists("Caddyfile"), out)
		}
	})

	t.Run("changed at the question", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		s.edit("Caddyfile", oldCaddy)
		askWith(t, true, &onRead{Reader: strings.NewReader("yes\n"), then: func() { s.edit("Caddyfile", edited) }})
		var out bytes.Buffer
		err := runHomeUpdate(context.Background(), &out, &out, updateOptions{})
		if err == nil || !strings.Contains(err.Error(), "Caddyfile changed after cyfr update showed what it changes") {
			t.Fatalf("the update answered %v\n%s", err, out.String())
		}
		s.nothingStopped()
		if got := read(t, "Caddyfile"); got != edited {
			t.Errorf("Caddyfile holds %q", got)
		}
	})

	t.Run("a link to where the person keeps it", func(t *testing.T) {
		if runtime.GOOS == "windows" {
			t.Skip("a link needs a privilege on Windows")
		}
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		theirs := filepath.Join(t.TempDir(), "Caddyfile")
		if err := os.WriteFile(theirs, []byte(oldCaddy), 0o640); err != nil {
			t.Fatal(err)
		}
		s.lose("Caddyfile")
		if err := os.Symlink(theirs, "Caddyfile"); err != nil {
			t.Fatal(err)
		}
		askWith(t, false, strings.NewReader(""))
		if out, err := s.run(context.Background()); err != nil {
			t.Fatalf("the update answered %v\n%s", err, out)
		}
		if to, err := os.Readlink("Caddyfile"); err != nil || to != theirs || read(t, theirs) != newCaddy {
			t.Errorf("Caddyfile leads to %q (%v), which holds %q", to, err, read(t, theirs))
		}
	})
}
