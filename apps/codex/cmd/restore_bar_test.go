// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"maps"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

const stillBarred = "it stays barred from starting"

// Whoever had .env open since before the restore, and saves it, takes no bar away
// and loses nothing: not where the restore is refused, not where it is not
// declared, and not where it is run again. What is said of the start is so.
func TestSavingEnvTakesNoBarAway(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the scenario's docker is a shell script")
	}
	const blob = "data/home/blobs/ab/x"
	for asks, compose := range map[string][]byte{access.RestoreRecord: shippedCompose(t), ".env": askingEnv(t)} {
		start := func(t *testing.T) (*restoreScenario, string) {
			r := newRestoreScenario(t, compose, nil, nil)
			r.edit(blob, "since")
			return r, string(r.live) + "\n# saved from an editor\n"
		}
		// cyfrd is what the compose file in place gives it.
		cyfrd := func(t *testing.T, r *restoreScenario) string {
			t.Helper()
			values, err := access.ReadEnvValues(asks)
			if err != nil && fileExists(asks) {
				t.Fatal(err)
			}
			return values[restoreBarrier]
		}
		untouched := func(t *testing.T, r *restoreScenario) {
			t.Helper()
			if got := read(t, blob); got != "since" {
				t.Errorf("of what CYFR holds, the restore changed a blob to %q", got)
			}
		}
		t.Run(asks+" refused", func(t *testing.T) {
			for _, live := range []bool{true, false} {
				r, saved := start(t)
				late := saved
				if live {
					// Opened while the restore worked, with the bar in it.
					late = string(barredText(t, []byte(saved), r.dir))
				}
				r.savedDuring(afterEveryChange, ".env")
				r.answer("late", late)
				if live {
					r.liveElsewhere()
				}
				_, err := r.restore(true)
				if err == nil || strings.Contains(err.Error(), stillBarred) || !strings.HasSuffix(err.Error(), "but for .env, which somebody changed since and which is left so. Start the stack again with 'cyfr up'") {
					t.Fatalf("live %t: cyfr restore answered %v", live, err)
				}
				if !live && !strings.Contains(err.Error(), "somebody saved .env while the restore worked") {
					t.Errorf("cyfr restore answered %v", err)
				}
				if got := read(t, ".env"); got != saved {
					t.Errorf("live %t: .env holds %q", live, got)
				}
				untouched(t, r)
				if err := refuseUndeclaredRestore(); err != nil || cyfrd(t, r) != "" {
					t.Errorf("live %t: cyfr up answers %v, and cyfrd is given the bar %q", live, err, cyfrd(t, r))
				}
			}
		})
		t.Run(asks+" not declared, and run again", func(t *testing.T) {
			r, saved := start(t)
			r.savedDuringCall(afterEveryChange, "restore-declare", ".env")
			r.answer("late", saved)
			r.answer("mark.exit", "1")
			_, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), "could not be declared") || !strings.Contains(err.Error(), stillBarred) || !strings.Contains(err.Error(), "then remove "+filepath.Join(r.project, filepath.FromSlash(access.RestoreRecord))) {
				t.Fatalf("cyfr restore answered %v", err)
			}
			if got := read(t, blob); got != "blob" {
				t.Fatalf("the snapshot is not back: %q", got)
			}
			kept := func(saved string) {
				t.Helper()
				saved = string(barredText(t, []byte(saved), r.dir))
				if got := read(t, ".env"); got != saved {
					t.Errorf(".env holds %q, want %q", got, saved)
				}
				if got := cyfrd(t, r); got != r.dir {
					t.Errorf("cyfrd is given the bar %q", got)
				}
				r.barred()
			}
			kept(saved)

			// Saved once more, now that the restore is over.
			r.edit(".env", saved)
			r.barred()

			r.edit(blob, "since")
			saved += "# and again\n"
			r.savedDuring(afterEveryChange, ".env")
			r.answer("late", saved)
			r.liveElsewhere()
			if _, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "other-host") || !strings.HasSuffix(err.Error(), stillBarred+". Run `"+restoreCommand(r.dir)+"` again") {
				t.Fatalf("the restore run again answered %v", err)
			}
			untouched(t, r)
			kept(saved)

			r.answer("eval.out", `CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[]}`+"\n")
			r.answer("mark.exit", "0")
			if out, err := r.restore(true); err != nil {
				t.Fatalf("the restore run at last answered %v\n%s", err, out)
			}
			if _, barred := restoreBarred(".env"); barred || read(t, ".env") != ofFolder(r.project, string(r.env)) || read(t, blob) != "blob" {
				t.Errorf("the declared restore left a bar (%t), or .env as %q", barred, read(t, ".env"))
			}
		})
		t.Run(asks+" declared", func(t *testing.T) {
			for _, bar := range []bool{false, true} {
				r, saved := start(t)
				late := saved
				if bar {
					late = string(barredText(t, []byte(saved), r.dir))
				}
				r.savedDuringCall(afterEveryChange, "restore-declare", ".env")
				r.answer("late", late)
				out, err := r.restore(true)
				if err != nil {
					t.Fatalf("cyfr restore answered %v\n%s", err, out)
				}
				if !strings.Contains(out, "Somebody saved .env while the restore worked. That is left as it is, and is not the snapshot's.\n") {
					t.Errorf("the restore said\n%s", out)
				}
				if got := read(t, ".env"); got != saved {
					t.Errorf(".env holds %q, want %q", got, saved)
				}
				if err := refuseUndeclaredRestore(); err != nil || cyfrd(t, r) != "" {
					t.Errorf("cyfr up answers %v, and cyfrd is given the bar %q", err, cyfrd(t, r))
				}
			}
		})
	}
}

// A record that does not say which snapshot was put back bars all the same, and is
// said; and so does one that is taken away before the restore is declared, since
// what is said of the start is seen to first.
func TestTheRestoresRecordBarsWhateverIsInIt(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the scenario's docker is a shell script")
	}
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	for _, text := range []string{"", "CYFR_RESTORE_INCOMPLETE=\n", "CYFR_RESTORE_INCOMPLETE='/p/b\n"} {
		if err := os.MkdirAll(filepath.Dir(access.RestoreRecord), 0o700); err != nil {
			t.Fatal(err)
		}
		r.edit(access.RestoreRecord, text)
		before := treeOf(t, r.project)
		out, restored := r.restore(true)
		for command, err := range map[string]error{"restore": restored, "up": refuseUndeclaredRestore()} {
			if err == nil || !strings.Contains(err.Error(), "its record, .cyfr/restore.env, does not say of which snapshot") {
				t.Errorf("under the record %q, cyfr %s answered %v\n%s", text, command, err, out)
			}
		}
		if !maps.Equal(before, treeOf(t, r.project)) {
			t.Errorf("under the record %q, something was changed", text)
		}
	}

	r.lose(access.RestoreRecord)
	docker := strings.Replace(restoreFakeDocker, afterEveryChange, afterEveryChange+`      case "$*" in *restore-declare*) rm .cyfr/restore.env ;; esac`+"\n", 1)
	if err := os.WriteFile(filepath.Join(r.fake, "docker"), []byte(docker), 0o755); err != nil {
		t.Fatal(err)
	}
	r.answer("mark.exit", "1")
	if _, err := r.restore(true); err == nil || !strings.Contains(err.Error(), stillBarred) {
		t.Fatalf("cyfr restore answered %v", err)
	}
	r.barred()

	// Where it cannot be, that is said.
	if os.Geteuid() == 0 {
		return
	}
	docker = strings.Replace(docker, "rm .cyfr/restore.env", "rm .cyfr/restore.env; mkdir -p .cyfr/restore.env/in", 1)
	if err := os.WriteFile(filepath.Join(r.fake, "docker"), []byte(docker), 0o755); err != nil {
		t.Fatal(err)
	}
	if _, err := r.restore(true); err == nil || strings.Contains(err.Error(), stillBarred) || !strings.Contains(err.Error(), "it could not be barred from starting (") {
		t.Fatalf("cyfr restore answered %v", err)
	}
}

// There is no moment while the restore's record stands in which .env, which the
// compose file of an earlier release alone asks, is without the bar: not as the
// restore is run, and not as it is run again over what it left undeclared.
func TestEnvHasTheBarAsLongAsTheRecordStands(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the scenario's docker is a shell script")
	}
	r := newRestoreScenario(t, askingEnv(t), nil, nil)
	const logged = `printf '%s%s\n' "$*" "$note" >> "$d/log"` + "\n"
	docker := strings.Replace(restoreFakeDocker, logged, logged+`[ ! -e .cyfr/restore.env ] || { echo . >> "$d/seen"; grep -q '^CYFR_RESTORE_INCOMPLETE=.' .env || printf '%s\n' "$*" >> "$d/unbarred"; }`+"\n", 1)
	if docker == restoreFakeDocker {
		t.Fatal("the scenario's docker logs no more")
	}
	if err := os.WriteFile(filepath.Join(r.fake, "docker"), []byte(docker), 0o755); err != nil {
		t.Fatal(err)
	}
	r.answer("mark.exit", "1")
	for _, what := range []string{"run", "run again", "run again over a saved .env"} {
		if what == "run again over a saved .env" {
			r.edit(".env", string(r.live)+"# saved\n")
		}
		os.Remove(filepath.Join(r.fake, "seen"))
		if _, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "could not be declared") {
			t.Fatalf("the restore %s answered %v", what, err)
		}
		if calls := strings.Count(read(t, filepath.Join(r.fake, "seen")), "."); calls < 5 {
			t.Fatalf("the restore %s made %d calls under its record", what, calls)
		}
		at := filepath.Join(r.fake, "unbarred")
		if !fileExists(at) {
			continue
		}
		// What somebody saved stays without it until the restore raises its bar.
		if left := read(t, at); what != "run again over a saved .env" || strings.Contains(left, " rm --force "+access.CyfrService) || strings.Contains(left, " config --format ") || strings.Contains(left, " run ") {
			t.Errorf("the restore %s left .env without the bar at\n%s", what, left)
		}
	}
}

// Going back over an earlier restore's bar takes the line out of .env at no time,
// and going back where there was none takes it out.
func TestGoingBackLeavesAnEarlierRestoresBar(t *testing.T) {
	for _, before := range []string{"", "/p/b"} {
		t.Chdir(t.TempDir())
		r := &restorer{updater: updater{engine: &fakeEngine{s: &fakeStack{t: t}, dir: "."}}, snap: &snapshotFiles{dir: "/p/b"}, barredBy: before}
		if err := os.WriteFile(".env", []byte("A=1\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		held, err := folderFile{name: ".env", linked: true}.read()
		if err != nil {
			t.Fatal(err)
		}
		r.held = map[string]folderFile{".env": held}
		if err := r.barEnv(); err != nil {
			t.Fatal(err)
		}
		if theirs, err := r.undoChanges(); err != nil || theirs != nil {
			t.Fatalf("going back answered %v, %v", theirs, err)
		}
		want := "A=1\n"
		if before != "" {
			want += "CYFR_RESTORE_INCOMPLETE=/p/b\n"
		}
		if got := read(t, ".env"); got != want {
			t.Errorf("with the bar of %q before, going back left .env as %q", before, got)
		}
	}
}

// A file that would configure CYFR and that the snapshot has not refuses the
// restore also where it came only as the restore worked, with nothing of CYFR's
// replaced; and so does another compose file.
func TestAFileThatAppearsMeanwhileRefusesTheRestore(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the scenario's docker is a shell script")
	}
	for name, says := range map[string]string{
		locusEnvFile:                  "CYFR's folder holds " + locusEnvFile + " and the snapshot has none",
		"docker-compose.override.yml": "CYFR's folder holds docker-compose.override.yml and the snapshot has none",
		"compose.override.yaml":       "CYFR's folder holds compose.override.yaml and the snapshot has none",
		caddyfile:                     "CYFR's folder holds " + caddyfile + " and the snapshot has none",
		"compose.yaml":                "the project holds compose.yaml and docker-compose.yml, of which docker compose loads one",
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.lose(caddyfile) })
			r.edit("data/home/blobs/ab/x", "since")
			before := treeOf(t, r.project)
			r.savedDuring(afterEveryChange, name)
			_, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), says) || !strings.HasSuffix(err.Error(), "Start the stack again with 'cyfr up'") {
				t.Fatalf("cyfr restore answered %v", err)
			}
			if got := read(t, name); got != lateEdit {
				t.Errorf("%s holds %q", name, got)
			}
			after := treeOf(t, r.project)
			delete(before, filepath.Join(r.project, name))
			delete(after, filepath.Join(r.project, name))
			if !maps.Equal(before, after) {
				t.Error("something else is not as it was")
			}
		})
	}

	// One that comes as the last part of the snapshot is in place is said.
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.savedDuringCall(afterEveryChange, "restore-declare", locusEnvFile)
	if out, err := r.restore(true); err != nil || !strings.Contains(out, "Somebody saved "+locusEnvFile+" while the restore worked.") {
		t.Errorf("cyfr restore answered %v\n%s", err, out)
	}
}
