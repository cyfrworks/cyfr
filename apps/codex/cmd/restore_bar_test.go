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
				r.savedDuring(afterEveryChange, ".env")
				r.answer("late", saved)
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
			if err == nil || !strings.Contains(err.Error(), "could not be declared") || !strings.Contains(err.Error(), stillBarred) || !strings.Contains(err.Error(), "then remove "+access.RestoreRecord) {
				t.Fatalf("cyfr restore answered %v", err)
			}
			if got := read(t, blob); got != "blob" {
				t.Fatalf("the snapshot is not back: %q", got)
			}
			kept := func(saved string) {
				t.Helper()
				if asks == ".env" {
					saved = string(barredText(t, []byte(saved), r.dir))
				}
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
			if _, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "other-host") || !strings.HasSuffix(err.Error(), stillBarred+". Run 'cyfr restore "+r.dir+"' again") {
				t.Fatalf("the restore run again answered %v", err)
			}
			untouched(t, r)
			kept(saved)

			r.answer("eval.out", `CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[]}`+"\n")
			r.answer("mark.exit", "0")
			if out, err := r.restore(true); err != nil {
				t.Fatalf("the restore run at last answered %v\n%s", err, out)
			}
			if _, barred := restoreBarred(".env"); barred || read(t, ".env") != string(r.env) || read(t, blob) != "blob" {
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
