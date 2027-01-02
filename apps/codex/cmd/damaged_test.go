// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"maps"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"testing/iotest"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/repotest"
)

const (
	// unreadSaid is how cyfrd ends on a database that does not read.
	unreadSaid = "open read what no release wrote"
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
				t.Errorf("the home holds %q, want the backup's %q", got, homeFiles)
			}
			asides := r.asides()
			if len(asides) != 1 {
				t.Fatalf("the homes set aside are %v", asides)
			}
			if got := folderOf(t, asides[0]); !maps.Equal(got, was) {
				t.Errorf("the damaged home holds %q, want it as it was, %q", got, was)
			}
			for _, says := range []string{
				"CYFR's database, data/home/home.db, is damaged (cyfrd: " + unreadSaid + ")",
				"The damaged database and the files beside it are in data/" + filepath.Base(asides[0]) + ". Delete them once you no longer need them:\n",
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

// A database that opens and is damaged further in is one as well: cyfrd names the
// step that found it. Where it still says that nobody has it, no word is asked.
func TestARestoreOverADatabaseDamagedFurtherIn(t *testing.T) {
	for _, step := range []string{"integrity_check", "leases", "server_meta", "migrations"} {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		r.damage()
		r.answer("check.err", "cyfrd: "+step+" read what no release wrote\n")
		r.answer("eval.err", "")
		r.answer("eval.exit", "0")
		r.answer("eval.out", `CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[]}`+"\n")
		askWith(t, false, strings.NewReader(""))
		out, err := r.restore(true)
		if err != nil || len(r.asides()) != 1 || read(t, databaseAt) != sqliteBytes {
			t.Errorf("%s: cyfr restore answered %v, and set aside %v\n%s", step, err, r.asides(), out)
		}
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
		"no terminal":     {false, func(string) string { return "" }, "If none does, run it again with --force"},
		"declined":        {true, func(folder string) string { return folder + "\nno\n" }, "You did not confirm that no other server uses the damaged database"},
		"nothing said":    {true, func(folder string) string { return folder + "\n\n" }, "You did not confirm that no other server uses the damaged database"},
		"the input ended": {true, func(folder string) string { return folder + "\n" }, "You did not confirm that no other server uses the damaged database"},
		"a yes cut off":   {true, func(folder string) string { return folder + "\nyes" }, "You did not confirm that no other server uses the damaged database"},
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
			if !strings.Contains(err.Error(), "CYFR does not start on its damaged database: run `"+restoreCommand(r.dir)+"` again") || strings.Contains(err.Error(), "with 'cyfr up'") {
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
// other reason are refused as ever, though nobody is said to hold it, with
// nothing put back. Another snapshot's bar is refused before
// (TestAnotherSnapshotsBarRefusesTheRestore).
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
		}, "Another process still uses CYFR's database"},
		"another server has it": {func(r *restoreScenario) {
			r.damage()
			r.answer("eval.exit", "0")
			r.answer("eval.err", "")
			r.answer("eval.out", live)
		}, "cyfr@other-host"},
		"its folder does not read": {func(r *restoreScenario) {
			r.answer("check.err", "cyfrd: open failed: disk I/O error\n")
			r.answer("check.exit", "70")
		}, "could not be checked (cyfrd ended with status 70: open failed: disk I/O error), so nothing was restored over it"},
		"cyfrd refuses it for a reason of its own": {func(r *restoreScenario) {
			r.answer("check.err", "cyfrd: the description: folder is another user's, or is not shut to every other\n")
			r.answer("check.exit", "78")
		}, "cyfrd ended with status 78: the description: folder is another user's"},
		"another schema's words, and more": {func(r *restoreScenario) {
			r.answer("check.err", "cyfrd: this release does not know sanctum's migration 0042 unrecognized diagnostic)\n")
			r.answer("check.exit", "78")
		}, "cyfrd ended with status 78: this release does not know sanctum's migration 0042 unrecognized diagnostic)"},
		"another schema's words, cut short": {func(r *restoreScenario) {
			r.answer("check.err", "cyfrd: the home had another sanctum migration 0041\n")
			r.answer("check.exit", "78")
		}, "cyfrd ended with status 78"},
		"a damaged database's words, cut short": {func(r *restoreScenario) {
			r.answer("check.err", "cyfrd: read what no release wrote\n")
			r.answer("check.exit", "70")
		}, "cyfrd ended with status 70: read what no release wrote"},
		"words that end as a damaged one's": {func(r *restoreScenario) {
			r.answer("check.err", "cyfrd: misread what no release wrote\n")
			r.answer("check.exit", "70")
		}, "cyfrd ended with status 70: misread what no release wrote"},
		"cyfrd ends as nothing here knows": {func(r *restoreScenario) { r.answer("check.exit", "137") },
			"cyfrd ended with status 137: it said nothing"},
		"its holders do not read, and it does": {func(r *restoreScenario) {
			r.damage()
			r.answer("check.exit", "0")
			r.answer("check.err", "")
		}, unreadSaid},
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

// The home a restore of another schema's database replaces is one as any other:
// a release that failed after it had changed it is restored over with no word.
func TestARestoreOverAnotherSchemasDatabase(t *testing.T) {
	for _, said := range []string{"this release does not know sanctum's migration 0042", "the home had another sanctum migration 0041 than this release has"} {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		r.edit(databaseAt, migratedDatabase)
		r.answer("check.err", "cyfrd: "+said+"\n")
		r.answer("check.exit", "78")
		askWith(t, false, strings.NewReader(""))
		out, err := r.restore(true)
		if err != nil || len(r.asides()) != 0 || read(t, databaseAt) != sqliteBytes {
			t.Errorf("%q: cyfr restore answered %v, and set aside %v\n%s", said, err, r.asides(), out)
		}
	}
}

// A restore's own bar says that no server has begun since, and of the home no more:
// one that another process has, a read of who has it that fails for a reason of
// its own or does not answer, and a refusal that is none of a half-written home's
// stop the restore that goes on as they stop any other.
func TestARestoresOwnBarGivesWayToNothingElse(t *testing.T) {
	const held = "cyfrd: another process holds this home\n"
	unanswered := func(status, err, out string) func(r *restoreScenario) {
		return func(r *restoreScenario) {
			r.answer("eval.exit", status)
			r.answer("eval.err", err)
			r.answer("eval.out", out)
		}
	}
	checked := func(status, err string, then func(r *restoreScenario)) func(r *restoreScenario) {
		return func(r *restoreScenario) {
			r.answer("check.exit", status)
			r.answer("check.err", err)
			if then != nil {
				then(r)
			}
		}
	}
	unread := "cyfrd: " + unreadSaid + "\n"
	for name, c := range map[string]struct {
		set  func(r *restoreScenario)
		says string
	}{
		"another process has it":                      {checked("75", held, nil), "Another process still uses CYFR's database"},
		"another process took it since":               {unanswered("75", held, ""), "another process holds this home"},
		"it took a damaged one since":                 {checked("70", unread, unanswered("75", held, "")), "another process holds this home"},
		"the read of who has it fails":                {checked("70", unread, unanswered("1", "", "")), "Reading who uses the database failed"},
		"the read of who has it says what is unknown": {checked("70", unread, unanswered("0", "", "CYFR_LIVE_SLOTS={}\n")), "CYFR did not say who uses its database"},
		"a damaged one, its holders fail otherwise":   {checked("70", unread, unanswered("70", "cyfrd: the transaction failed\n", "")), "the transaction failed"},
		"a whole home, its holders damaged":           {unanswered("70", unread, ""), unreadSaid},
		"a refusal that says nothing":                 {checked("78", "", nil), "cyfrd ended with status 78: it said nothing"},
		"a refusal of its own":                        {checked("78", "cyfrd: the description: folder is another home's than home_id\n", nil), "another home's than home_id"},
		"another file's description":                  {checked("78", "cyfrd: the description at /srv/cyfr/home/homeXjson cannot be read\n", nil), "homeXjson cannot be read"},
		"a refusal closed twice":                      {checked("78", "cyfrd: "+noHome+")\n", nil), noHome + ")"},
		"a fault closed twice":                        {checked("70", "cyfrd: "+unreadSaid+")\n", nil), unreadSaid + ")"},
		"its holders' refusal closed twice":           {checked("70", unread, unanswered("70", "cyfrd: "+unreadSaid+"))\n", "")), unreadSaid + "))"},
		"its holders' fault with another status":      {checked("70", unread, unanswered("75", unread, "")), "status 75"},
		"one that was live, and the read fails since": {checked("70", unread, func(r *restoreScenario) { liveThenDamaged(r, unread) }), "After the stop a server still used the database"},
		"one that had it, and it does not read since": {checked("70", unread, func(r *restoreScenario) { r.answer("check.held", "1") }), "After the stop another process still used CYFR's database"},
		"half a refusal's words":                      {checked("1", "cyfrd: "+noHome+"\n", nil), "cyfrd ended with status 1"},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			r.edit(".env", string(r.live)+restoreBarrier+"="+r.dir+"\n")
			c.set(r)
			was := treeOf(t, filepath.Join(r.project, "data"))
			askWith(t, false, strings.NewReader(""))
			forced(t)
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("cyfr restore answered %v, want it to say %q\n%s", err, c.says, out)
			}
			r.stoppedUndeclared()
			if !maps.Equal(was, treeOf(t, filepath.Join(r.project, "data"))) {
				t.Error("the refused restore wrote into data/")
			}
		})
	}
}

// liveThenDamaged has one read of who has the home name a server, and every later
// one fail as err says.
func liveThenDamaged(r *restoreScenario, err string) {
	r.answer("eval.live", "1")
	r.answer("eval-live.out", `CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}`+"\n")
	r.answer("eval.out", "")
	r.answer("eval.err", err)
	r.answer("eval.exit", "70")
}

// Whoever had the home once is asked after until nobody has: a server that is
// gone at the next read is no reason to refuse.
func TestARestoresOwnBarWaitsForWhoeverHadTheHome(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.edit(".env", string(r.live)+restoreBarrier+"="+r.dir+"\n")
	liveThenDamaged(r, "")
	r.answer("eval.out", `CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[]}`+"\n")
	r.answer("eval.exit", "0")
	r.answer("check.held", "1")
	askWith(t, false, strings.NewReader(""))
	if out, err := r.restore(true); err != nil || len(r.asides()) != 0 {
		t.Errorf("cyfr restore answered %v, and set aside %v\n%s", err, r.asides(), out)
	}
}

// A database that is an empty file is there: who has its home is asked, and the
// home is kept, with what else is in it. One that is held is refused.
func TestARestoreOverAnEmptyDatabaseKeepsTheHome(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.edit(databaseAt, "")
	r.edit("data/home/blobs/cd/y", "since")
	was := treeOf(t, filepath.Join(r.project, "data"))
	r.answer("check.err", "cyfrd: another process holds this home\n")
	r.answer("check.exit", "75")
	askWith(t, false, strings.NewReader(""))
	if out, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "Another process still uses CYFR's database") || !maps.Equal(was, treeOf(t, filepath.Join(r.project, "data"))) {
		t.Fatalf("cyfr restore over a held home answered %v\n%s", err, out)
	}
	// Who has it is written nowhere in it, so a person says that nobody has.
	r.answer("check.err", "cyfrd: "+noHome+"\n")
	r.answer("check.exit", "78")
	r.answer("eval.db", "none")
	r.answer("eval.out", "")
	r.answer("eval.err", "cyfrd: the transaction failed\n")
	r.answer("eval.exit", "70")
	if out, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "run it again with --force") || !maps.Equal(was, treeOf(t, filepath.Join(r.project, "data"))) {
		t.Fatalf("cyfr restore with nobody to ask answered %v\n%s", err, out)
	}
	forced(t)
	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("cyfr restore --force answered %v\n%s", err, out)
	}
	if asides := r.asides(); len(asides) != 1 || read(t, filepath.Join(asides[0], "blobs/cd/y")) != "since" || read(t, filepath.Join(asides[0], "home.db")) != "" {
		t.Errorf("the home that was there is not kept: %v", asides)
	}
	if got := folderOf(t, filepath.Join(r.project, "data", "home")); !maps.Equal(got, homeFiles) {
		t.Errorf("the home holds %q, want %q", got, homeFiles)
	}
}

// What cyfrd ends on of a home that is not whole is told for what it is, in the
// words and by the status it ends with (contracts/vectors/restore_barrier.json), and
// for nothing else: by that a restore goes over what is there, or leaves it.
func TestAHomeThatIsNotWholeIsToldByCyfrdsWords(t *testing.T) {
	var vector struct {
		Homes []struct {
			Why, Is, Says string
			Code          int
		}
	}
	if err := json.Unmarshal(repotest.Vector(t, "restore_barrier.json"), &vector); err != nil {
		t.Fatal(err)
	}
	empty := &restorer{damage: noHome}
	tells := map[string]struct {
		code int
		of   func(said string) bool
	}{
		"unread":       {access.ExitFaulted, access.SaysUnread},
		"absent":       {access.ExitRefused, func(said string) bool { return said == noHome }},
		"no_holders":   {access.ExitFaulted, func(said string) bool { return empty.saysNoHolder(said) && !access.SaysUnread(said) }},
		"half":         {access.ExitRefused, func(said string) bool { return slices.Contains(leftHalf, said) }},
		"other_schema": {access.ExitRefused, otherSchema},
	}
	halves := 0
	for _, home := range vector.Homes {
		if _, known := tells[home.Is]; !known {
			t.Errorf("%s: nothing here is %q", home.Why, home.Is)
		}
		if home.Is == "half" {
			halves++
		}
		for is, tell := range tells {
			if tell.of(home.Says) != (is == home.Is) {
				t.Errorf("%s: %q is told for %s: %v", home.Why, home.Says, is, is != home.Is)
			}
			if is == home.Is && tell.code != home.Code {
				t.Errorf("%s: it ends with %d, and %d is gone by", home.Why, home.Code, tell.code)
			}
		}
	}
	if halves != len(leftHalf) {
		t.Errorf("cyfrd has %d ways of a home that is half there, and %d are read", halves, len(leftHalf))
	}
}

// A migration's number is read as cyfrd writes one: of four digits, or as many more
// as it has, and within what it counts to.
func TestAnotherSchemaIsToldByAMigrationsNumber(t *testing.T) {
	for number, told := range map[string]bool{
		"0000": true, "0042": true, "9999": true, "10000": true, "9223372036854775807": true,
		"": false, "42": false, "042": false, "00042": false, "010000": false, "9223372036854775808": false, "-001": false, "+042": false, "0x2a": false, "0042 ": false,
	} {
		for _, said := range []string{"this release does not know sanctum's migration " + number, "the home had another aqua_memory migration " + number + " than this release has"} {
			if otherSchema(said) != told {
				t.Errorf("%q tells of another schema: %v, want %v", said, !told, told)
			}
		}
	}
}

// A home that this very restore left half written, cut short, may be refused for
// what is missing of it. It is put back whole, and what was there is kept.
func TestARestoreCutShortGoesOnOverAHalfWrittenHome(t *testing.T) {
	for _, said := range append(slices.Clone(leftHalf), noHome) {
		t.Run(said, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			r.edit("data/home/blobs/ab/x", "half")
			r.edit(".env", string(r.live)+restoreBarrier+"="+r.dir+"\n")
			r.answer("check.err", "cyfrd: "+said+"\n")
			r.answer("check.exit", "78")
			r.answer("eval.out", "")
			r.answer("eval.err", "cyfrd: "+said+"\n")
			r.answer("eval.exit", "78")
			if said == noHome {
				r.answer("eval.err", "cyfrd: "+noHolders+"\n")
				r.answer("eval.exit", "70")
			}
			askWith(t, false, strings.NewReader(""))
			out, err := r.restore(true)
			if err != nil {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
			if got := folderOf(t, filepath.Join(r.project, "data", "home")); !maps.Equal(got, homeFiles) {
				t.Errorf("the home holds %q, want %q", got, homeFiles)
			}
			if asides := r.asides(); len(asides) != 1 || read(t, filepath.Join(asides[0], "blobs/ab/x")) != "half" {
				t.Errorf("what was there is not kept: %v", asides)
			}
		})
	}
}

// What a damaged database is said to be is said where the question is asked, so
// that whoever sends the rest of the output elsewhere reads both.
func TestADamagedDatabaseIsSaidWhereItIsAskedAbout(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.damage()
	askWith(t, true, iotest.OneByteReader(strings.NewReader(r.folderName()+"\nno\n")))
	var out, errOut bytes.Buffer
	if err := runRestore(t.Context(), r.dir, true, &out, &errOut); err == nil {
		t.Fatal("the declined restore went on")
	}
	for _, said := range []string{"is damaged (cyfrd: " + unreadSaid + ")", "The damaged files are not deleted", "Restore over it?"} {
		if !strings.Contains(errOut.String(), said) || strings.Contains(out.String(), said) {
			t.Errorf("%q is not said where the question is alone:\n%s\n---\n%s", said, out.String(), errOut.String())
		}
	}
}

// What a restore says before it asks for the folder's name fits the home: one
// whose database does not read cannot be backed up first, and is not advised to
// be; one that runs can; and of any other the backup is advised with what it
// takes, since whether it reads is not known.
func TestARestoreAdvisesABackupAsTheDatabaseReads(t *testing.T) {
	const (
		first  = "To keep what is in it now, stop here and run 'cyfr backup' first.\n"
		unsure = "To keep what is in it now, stop here and run 'cyfr backup' first. That works only if the database can be read, which cyfr cannot tell from here.\n"
		keeps  = "Its database is damaged, so 'cyfr backup' cannot copy it."
	)
	for name, c := range map[string]struct{ state, log, exit, says string }{
		"started over and over":          {"restarting", "cyfrd: " + unreadSaid + "\n", "0", keeps},
		"stopped":                        {"exited", "cyfrd: " + unreadSaid + "\n", "0", keeps},
		"running":                        {"running", "", "0", first},
		"running, or started once more":  {"running", "cyfrd: " + unreadSaid + "\n", "0", unsure},
		"stopped otherwise":              {"exited", "cyfrd: the home is held by another\n", "0", unsure},
		"stopped, and its log is silent": {"exited", "", "0", unsure},
		"its log does not read":          {"running", "", "1", unsure},
		"no container":                   {"", "", "0", unsure},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			if c.state != "" {
				r.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfrd-1", State: c.state}}}
			}
			r.answer("container-logs.err", c.log)
			r.answer("container-logs.exit", c.exit)
			askWith(t, true, strings.NewReader("no\n"))
			out, err := r.restore(true)
			if err == nil {
				t.Fatalf("the declined restore went on:\n%s", out)
			}
			for _, said := range []string{first, unsure, keeps} {
				if strings.Contains(out, said) != (said == c.says) {
					t.Errorf("the restore says\n%s\nwant %q of them alone", out, c.says)
				}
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
		s.engine.startErr = errors.New("cyfr backup: CYFR did not start: " + access.DatabaseUnread + " (cyfrd: " + unreadSaid + "), so it was stopped")
		out, err := s.backup()
		if err == nil {
			t.Fatalf("cyfr backup answered no failure\n%s", out)
		}
		for _, says := range []string{"The backup is complete", access.DatabaseUnread, "`cyfr restore <backup>`", "\n  " + filepath.Base(s.snapshotDir()) + "  release 0.8.0"} {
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
		const want = "Interrupted. The backup is complete. CYFR was started again, and may still be starting. What runs now: cyfrd (restarting), teller (running). `cyfr access status` shows it again, and `cyfr up` waits until it is up."
		if err == nil || err.Error() != want || ExitStatus(err) != exitInterrupted {
			t.Fatalf("cyfr backup answered %v (exit %d), want %q\n%s", err, ExitStatus(err), want, out)
		}
	})
	t.Run("interrupted, and Docker says nothing", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.edit(databaseAt, sqliteBytes)
		s.engine.startErr, s.engine.stalls = access.ErrWaitStopped, true
		if leftWithin > 5*time.Second {
			t.Errorf("the look at what runs may take %s", leftWithin)
		}
		saved := leftWithin
		t.Cleanup(func() { leftWithin = saved })
		leftWithin = 10 * time.Millisecond
		_, err := s.backup()
		const want = "Interrupted. The backup is complete. CYFR was started again, and may still be starting. `cyfr access status` shows what runs, and `cyfr up` waits until it is up."
		if err == nil || err.Error() != want || ExitStatus(err) != exitInterrupted {
			t.Errorf("cyfr backup answered %v (exit %d), want %q", err, ExitStatus(err), want)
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
