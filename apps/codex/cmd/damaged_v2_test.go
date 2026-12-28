// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import (
	"bytes"
	"context"
	"errors"
	"maps"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"testing/iotest"

	"github.com/cyfr/codex/internal/access"
)

const (
	// unreadSaid is how cyfrd ends on a database that does not read.
	unreadSaid = "/srv/cyfr/home/home.db: open read what no release wrote"
	testCheck  = "admin check --description /srv/cyfr/home/home.json"
)

// damage has the scenario's home answer as one whose database does not read:
// its check, and the read of who has it open.
func (r *restoreScenario) damage() {
	r.t.Helper()
	r.edit(databaseAt, "SQLite format 3\x00damaged")
	for _, key := range []string{"check", "eval"} {
		r.answer(key+".out", "")
		r.answer(key+".err", "cyfrd: "+unreadSaid+"\n")
		r.answer(key+".exit", "70")
	}
}

// forced has the test's restores run with --force.
func forced(t *testing.T) {
	t.Helper()
	restoreForce = true
	t.Cleanup(func() { restoreForce = false })
}

// asides are the homes that were set aside in the scenario's data folder.
func (r *restoreScenario) asides() []string {
	r.t.Helper()
	found, err := filepath.Glob(filepath.Join(r.project, "data", "home.*"))
	if err != nil {
		r.t.Fatal(err)
	}
	return found
}

// A home whose database does not read is restored over once somebody takes it
// on themselves that no other server has it, by --force or at the terminal: the
// folder is moved aside whole, nothing of it is removed, the snapshot is put in
// its place, and where the damaged one is said last.
func TestARestoreOverADamagedDatabaseSetsItAside(t *testing.T) {
	for name, given := range map[string]func(t *testing.T, r *restoreScenario){
		"--force": func(t *testing.T, r *restoreScenario) {
			askWith(t, false, strings.NewReader(""))
			forced(t)
		},
		"a yes at the terminal": func(t *testing.T, r *restoreScenario) {
			askWith(t, true, iotest.OneByteReader(strings.NewReader(r.folderName()+"\nyes\n")))
		},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			r.damage()
			r.edit("data/home/blobs/ab/x", "since")
			was := folderOf(t, filepath.Join(r.project, "data", "home"))
			given(t, r)
			out, err := r.restore(true)
			if err != nil {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
			if got := folderOf(t, filepath.Join(r.project, "data", "home")); !maps.Equal(got, homeFiles) {
				t.Errorf("the home holds %q, want the snapshot's %q", got, homeFiles)
			}
			asides := r.asides()
			if len(asides) != 1 {
				t.Fatalf("the homes set aside are %v", asides)
			}
			if got := folderOf(t, asides[0]); !maps.Equal(got, was) {
				t.Errorf("the damaged home holds %q, want it as it was, %q", got, was)
			}
			for _, says := range []string{
				"CYFR's database, data/home/home.db, is damaged (cyfrd: " + unreadSaid + ").\n",
				"The damaged database, and all that was beside it, is in data/" + filepath.Base(asides[0]) + ". Once you need it no more, remove it with:\n",
			} {
				if !strings.Contains(out, says) {
					t.Errorf("the restore does not say %q:\n%s", says, out)
				}
			}
			inOrder(t, r.log(), "stop cyfrd", testCheck, testLive, "--entrypoint mv", testOffline+testMark, "ENGINE start restore")
			if _, barred := restoreBarred(".env"); barred {
				t.Error("the declared restore stays barred")
			}
		})
	}
}

// Without that, a damaged database is left where it is, with the snapshot and
// .env as they were, and no advice to start CYFR on it.
func TestARestoreOverADamagedDatabaseWaitsForAWord(t *testing.T) {
	for name, c := range map[string]struct {
		terminal bool
		typed    func(folder string) string
		says     string
	}{
		"no terminal":     {false, func(string) string { return "" }, "Where none has, run it again with --force"},
		"declined":        {true, func(folder string) string { return folder + "\nno\n" }, "the restore was not to go on without that"},
		"nothing said":    {true, func(folder string) string { return folder + "\n\n" }, "the restore was not to go on without that"},
		"the input ended": {true, func(folder string) string { return folder + "\n" }, "the restore was not to go on without that"},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			r.damage()
			compose, env, was := read(t, "docker-compose.yml"), read(t, ".env"), treeOf(t, filepath.Join(r.project, "data"))
			askWith(t, c.terminal, iotest.OneByteReader(strings.NewReader(c.typed(r.folderName()))))
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("cyfr restore answered %v, want it to say %q\n%s", err, c.says, out)
			}
			if !strings.Contains(err.Error(), "CYFR does not start on its damaged database: run 'cyfr restore "+r.dir+"' again") || strings.Contains(err.Error(), "with 'cyfr up'") {
				t.Errorf("the refusal advises a start on the damaged database: %v", err)
			}
			r.stoppedUndeclared()
			r.configAsBefore(compose, env)
			if !maps.Equal(was, treeOf(t, filepath.Join(r.project, "data"))) {
				t.Error("the refused restore wrote into data/")
			}
		})
	}
}

// Nothing but a database that does not read gives way to --force: a home that
// another process has, one another server has, one whose reading fails for any
// other reason, and one that another snapshot's restore was cut short in are
// refused as ever, with nothing put back.
func TestForceGivesWayToNothingElse(t *testing.T) {
	const live = `CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}` + "\n"
	for name, c := range map[string]struct {
		set  func(r *restoreScenario)
		says string
	}{
		"another process has it": {func(r *restoreScenario) {
			r.damage()
			r.answer("check.err", "cyfrd: another process has this home open\n")
			r.answer("check.exit", "75")
		}, "Another process still has CYFR's database"},
		"another server has it": {func(r *restoreScenario) {
			r.damage()
			r.answer("eval.exit", "0")
			r.answer("eval.err", "")
			r.answer("eval.out", live)
		}, "cyfr@other-host"},
		"its folder does not read": {func(r *restoreScenario) {
			for _, key := range []string{"check", "eval"} {
				r.answer(key+".out", "")
				r.answer(key+".err", "cyfrd: /srv/cyfr/home/home.db: disk I/O error\n")
				r.answer(key+".exit", "70")
			}
		}, "disk I/O error"},
		"its holders do not read, and it does": {func(r *restoreScenario) {
			r.damage()
			r.answer("check.exit", "0")
			r.answer("check.err", "")
		}, unreadSaid},
		"another snapshot's restore was cut short in it": {func(r *restoreScenario) {
			r.damage()
			r.edit(".env", string(r.live)+restoreBarrier+"=/elsewhere/backups/20260101T000000Z\n")
		}, "the bar in .env is that of a restore of /elsewhere/backups/20260101T000000Z cut short"},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			c.set(r)
			was := treeOf(t, filepath.Join(r.project, "data"))
			askWith(t, false, strings.NewReader(""))
			forced(t)
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("cyfr restore --force answered %v, want it to say %q\n%s", err, c.says, out)
			}
			r.stoppedUndeclared()
			if !maps.Equal(was, treeOf(t, filepath.Join(r.project, "data"))) {
				t.Error("the refused restore wrote into data/")
			}
		})
	}
}

// A damaged database that this same restore left, cut short, is put back whole
// with no word asked: its bar has kept every server off it since.
func TestARestoreCutShortGoesOnOverADamagedDatabase(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.damage()
	r.edit(".env", string(r.live)+restoreBarrier+"="+r.dir+"\n")
	askWith(t, false, strings.NewReader(""))
	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("cyfr restore answered %v\n%s", err, out)
	}
	if got := folderOf(t, filepath.Join(r.project, "data", "home")); !maps.Equal(got, homeFiles) {
		t.Errorf("the home holds %q, want %q", got, homeFiles)
	}
}

// What a restore says before it asks for the folder's name fits the home: one
// whose database does not read cannot be backed up first, and is not advised to
// be.
func TestARestoreAdvisesNoBackupOfADamagedDatabase(t *testing.T) {
	const first, keeps = "run cyfr backup first", "Its database is damaged, so cyfr backup cannot copy it."
	for name, c := range map[string]struct {
		state, log string
		damaged    bool
	}{
		"started over and over": {"restarting", "cyfrd: " + unreadSaid + "\n", true},
		"stopped":               {"exited", "cyfrd: " + unreadSaid + "\n", true},
		"running":               {"running", "cyfrd: " + unreadSaid + "\n", false},
		"stopped otherwise":     {"exited", "cyfrd: the home is held by another\n", false},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			r.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfrd-1", State: c.state}}}
			r.answer("container-logs.err", c.log)
			askWith(t, true, strings.NewReader("no\n"))
			out, err := r.restore(true)
			if err == nil {
				t.Fatalf("the declined restore went on:\n%s", out)
			}
			if strings.Contains(out, first) == c.damaged || strings.Contains(out, keeps) != c.damaged {
				t.Errorf("the restore says\n%s", out)
			}
			r.nothingStopped()
		})
	}
}

// A backup whose CYFR does not open again on its database says so with the
// snapshots there are, and not to start it; one that is interrupted while it
// waits says what came of it and what runs, holds no lock, and ends as an
// interruption does.
func TestABackupWhoseStartDoesNotEndWell(t *testing.T) {
	t.Run("a damaged database", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.edit(databaseAt, sqliteBytes)
		s.engine.startErr = errors.New("cyfr backup: the stack did not start: " + access.DatabaseUnread + " (cyfrd: " + unreadSaid + "), so it was stopped")
		out, err := s.backup()
		if err == nil {
			t.Fatalf("cyfr backup answered no failure\n%s", out)
		}
		for _, says := range []string{"The snapshot is whole", access.DatabaseUnread, "`cyfr restore <snapshot>`", "\n  " + filepath.Base(s.snapshotDir()) + "  release 0.8.0"} {
			if !strings.Contains(err.Error(), says) {
				t.Errorf("cyfr backup answered %v, want it to say %q", err, says)
			}
		}
		if strings.Contains(err.Error(), "'cyfr up' starts it") {
			t.Errorf("cyfr backup advises a start on the damaged database: %v", err)
		}
	})
	t.Run("interrupted", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.edit(databaseAt, sqliteBytes)
		s.engine.startErr = access.ErrWaitStopped
		s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfrd-1", State: "restarting"}, {Service: "teller", Name: "p-teller-1", State: "running"}, {Service: "locus", Name: "p-locus-1", State: "exited"}}}
		out, err := s.backup()
		const want = "Interrupted. The snapshot is whole. The stack was started again, and cyfr waits no more for it to open. What runs now: cyfrd (restarting), teller (running). `cyfr access status` shows it again, and `cyfr up` waits for it."
		if err == nil || err.Error() != want || ExitStatus(err) != exitInterrupted {
			t.Fatalf("cyfr backup answered %v (exit %d), want %q\n%s", err, ExitStatus(err), want, out)
		}
	})
	t.Run("the wait is the command's", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.edit(databaseAt, sqliteBytes)
		ctx, stop := context.WithCancel(t.Context())
		defer stop()
		if err := runBackup(ctx, &bytes.Buffer{}, &bytes.Buffer{}); err != nil {
			t.Fatal(err)
		}
		if stop(); s.engine.startCtx.Err() == nil {
			t.Error("the backup's start heeds no interrupt")
		}
	})
}

// A backup says that it holds every key and belongs on another machine too, and
// draws each stop once.
func TestABackupSaysWhatItHolds(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit(databaseAt, sqliteBytes)
	s.answer("ps.out", "cyfrd\nteller\n")
	for _, name := range []string{"stop-cyfrd", "stop-teller", "stop-all"} {
		s.answer(name+".err", " Container "+name+" Stopped\n")
	}
	out, err := s.backup()
	if err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	if !strings.Contains(out, "\n"+snapshotSecret+"\n") {
		t.Errorf("cyfr backup does not say what it holds:\n%s", out)
	}
	if strings.Contains(out, "stop-all") || strings.Count(out, "stop-cyfrd") != 1 {
		t.Errorf("cyfr backup draws its stops as\n%s", out)
	}
	if !slices.ContainsFunc(s.log(), func(line string) bool { return strings.HasSuffix(line, " stop") }) {
		t.Errorf("the rest of the stack was not stopped:\n%s", strings.Join(s.log(), "\n"))
	}
}
