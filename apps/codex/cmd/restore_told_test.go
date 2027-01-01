// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !windows

package cmd

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

// ownerRefusals are what the engine says of a folder whose project is another's, or
// may be, each as it says it, by what it says of it.
func ownerRefusals(t *testing.T) map[string]error {
	t.Helper()
	refused := map[string]error{}
	for says, c := range map[string]struct {
		other string // the other folder's .env, "" for no such folder
		rows  map[string]string
		fails bool
	}{
		"so one of the two is a copy of the other. To act on that CYFR": {access.ProjectVar + "=home\n", map[string]string{"volume": `["home_cyfr-folder","OTHER","home"]`}, false},
		"is yours to say. If it was, run `cyfr up`":                     {"", map[string]string{"volume": `["home_cyfr-folder","OTHER","home"]`}, false},
		"no other folder is given it while it does. If that CYFR":       {"", map[string]string{"volume": `["home_cyfr-folder","OTHER","home"]`, "ps": `["OTHER","running"]`}, false},
		"which folder's CYFR made them. If it is this folder's":         {"", map[string]string{"network": `["home_default"]`}, false},
		"the daemon is away": {"", nil, true},
	} {
		here, other := t.TempDir(), filepath.Join(t.TempDir(), "other")
		err := os.WriteFile(filepath.Join(here, ".env"), []byte(access.ProjectVar+"=home\n"), 0o600)
		if err == nil && c.other != "" {
			err = errors.Join(os.Mkdir(other, 0o755), os.WriteFile(filepath.Join(other, ".env"), []byte(c.other), 0o600))
		}
		if err != nil {
			t.Fatal(err)
		}
		e, err := access.Open(here, observedDocker(func(_ context.Context, call access.Call) (access.Result, error) {
			if c.fails {
				return access.Result{}, errors.New("the daemon is away")
			}
			if call.Args[0] == "volume" && !slices.Contains(call.Args, "label=run.cyfr.folder") {
				return access.Result{}, nil
			}
			return access.Result{Stdout: []byte(strings.ReplaceAll(c.rows[call.Args[0]], "OTHER", other))}, nil
		}))
		if err != nil {
			t.Fatal(err)
		}
		err = e.CheckOwner(context.Background())
		if err == nil || !strings.Contains(err.Error(), "Nothing was started or changed") {
			t.Fatalf("%s: the engine answered %v", says, err)
		}
		refused[says] = err
	}
	return refused
}

// saysNothingChanged is what no restore says once it has stopped the stack.
var saysNothingChanged = regexp.MustCompile(`(?i)nothing was (started or )?changed`)

// A restore that has stopped the stack ends in one of these ways, and says what
// became of the stack and of CYFR's folder, and what to do. Whatever refused it, it
// does not say that nothing was changed, as the same refusal does before the stop.
// What a program of CYFR's prints of its own work is that program's word.
func TestARestoreSaysWhatIsSoOnceItHasStoppedTheStack(t *testing.T) {
	const (
		again    = "Start the stack again with 'cyfr up'"
		asItWas  = ".\nThe stack is left stopped and nothing of the snapshot was put back; every file it had changed in CYFR's folder is as it was"
		stays    = "cyfr does not start it"
		declared = "restore " + testDeclared + " is declared"
	)
	// as sets what the program that docker runs for name answers, which fails.
	as := func(name, says string) func(r *restoreScenario, stop func()) {
		return func(r *restoreScenario, _ func()) { r.answer(name+".exit", "1"); r.answer(name+".err", says) }
	}
	// last does what do does as the restore looks a last time, before the first part of
	// CYFR is replaced and with every file changed.
	last := func(do func(r *restoreScenario, stop func()) error) func(r *restoreScenario, stop func()) {
		return func(r *restoreScenario, stop func()) {
			r.engine.owner = func() error { return do(r, stop) }
		}
	}
	// at does what do does once docker has answered the first call that has the words.
	at := func(words string, do func(r *restoreScenario, stop func())) func(r *restoreScenario, stop func()) {
		return func(r *restoreScenario, stop func()) {
			opened, done := openEngine, false
			r.t.Cleanup(func() { openEngine = opened })
			openEngine = func(dir string) (stackEngine, error) {
				e, err := opened(dir)
				if err != nil {
					return nil, err
				}
				return dockerOf{e, observedDocker(func(ctx context.Context, c access.Call) (access.Result, error) {
					res, err := e.Docker().Run(ctx, c)
					if !done && strings.Contains(strings.Join(c.Args, " "), words) {
						done = true
						do(r, stop)
					}
					return res, err
				})}, nil
			}
		}
	}
	// inTheWay puts a folder at name, so that no file is written or read there.
	inTheWay := func(r *restoreScenario, name string) {
		if err := errors.Join(os.RemoveAll(name), os.Mkdir(name, 0o755)); err != nil {
			r.t.Error(err)
		}
	}
	type way struct {
		does  func(r *restoreScenario, stop func())
		tells []string
		// ends is what the last of it is.
		ends string
		// noStart is --no-start.
		noStart bool
		// fine is that it ends well, in what it prints.
		fine bool
	}
	ways := map[string]way{
		"the stop failed": {as("stop-all", "x"), []string{"docker compose stop failed", ".\nThe stack may be partly stopped and nothing was restored; stop it with 'cyfr down' and run `"}, "` again", false, false},
		"interrupted as it stopped": {at(" stop", func(_ *restoreScenario, stop func()) { stop() }),
			[]string{"cyfr restore was interrupted during the stop; the stack is left stopped and nothing was restored"}, "Start it again with 'cyfr up'", false, false},

		"interrupted before the first part": {last(func(_ *restoreScenario, stop func()) error { stop(); return nil }), []string{"cyfr restore was interrupted" + asItWas}, again, false, false},
		"a file of the folder that appeared": {last(func(r *restoreScenario, _ func()) error {
			r.edit("docker-compose.override.yml", "services: {}\n")
			return nil
		}),
			[]string{"CYFR's folder holds docker-compose.override.yml and the snapshot has none, so what is put back would run with it. Give it another name", asItWas}, again, false, false},
		"another compose file that appeared": {last(func(r *restoreScenario, _ func()) error { r.edit("compose.yaml", "services: {}\n"); return nil }),
			[]string{"cannot be restored: the project holds compose.yaml and docker-compose.yml", asItWas}, again, false, false},
		"a file that somebody saved": {last(func(r *restoreScenario, _ func()) error { r.edit(".env", "A=1\n"); return nil }),
			[]string{"somebody saved .env while the restore worked" + asItWas + ", but for .env, which somebody changed since and which is left so"}, again, false, false},
		"what the program answered": {as("eval", "x"), []string{asItWas}, again, false, false},
		"a file that does not go back": {last(func(r *restoreScenario, _ func()) error {
			inTheWay(r, "keeper.seccomp.json")
			return errors.New("refused; nothing was changed")
		}),
			[]string{"refused.\nThe stack is left stopped and nothing of the snapshot was put back; the files of CYFR's folder could not all be put back as they were (", "so some may be the snapshot's, and it stays barred from starting. Run `"}, "` again", false, false},
		"a bar that stays": {last(func(r *restoreScenario, _ func()) error {
			inTheWay(r, filepath.FromSlash(access.RestoreRecord))
			return errors.New("refused; nothing was changed")
		}), []string{"refused" + asItWas + ". Its bar on starting could not be taken away ("}, "and start the stack again with 'cyfr up'", false, false},

		"a part that is not written": {last(func(r *restoreScenario, _ func()) error { r.writesStall(); return nil }),
			[]string{"Putting the snapshot back failed: ", ".\nThe stack is left stopped and is not declared restored, and it stays barred from starting. The files of CYFR's folder are the snapshot's. Fix the cause and run `"}, "` again, which puts every part back from the start", false, false},
		"not declared": {as("mark", "x"),
			[]string{"Every part of the snapshot is back, but the restore could not be declared: ", ".\nThe stack is left stopped, and it stays barred from starting. Fix the cause and run `", "take the " + restoreBarrier + " line out of "}, string(filepath.Separator) + ".env", false, false},
		"declared, and its bar stays": {at("restore-declare", func(r *restoreScenario, _ func()) { inTheWay(r, filepath.FromSlash(access.RestoreRecord)) }),
			[]string{declared + ", but its bar on starting could not be taken away (", "take the " + restoreBarrier + " line out of "}, string(filepath.Separator) + ".env, and start the stack with 'cyfr up'", false, false},
		"interrupted once declared": {at("restore-declare", func(_ *restoreScenario, stop func()) { stop() }),
			[]string{"cyfr restore was interrupted; every part is back and the restore is declared, and the stack is left stopped"}, "Start it with 'cyfr up'", false, false},
		"no AppArmor profile": {func(r *restoreScenario, _ func()) { appArmorOn(r.t); personAtTerminal = func() bool { return false } },
			[]string{"which this machine has not loaded, so nothing was started. Run `"}, "\nEvery part is back and the " + declared + ", and the stack is left stopped", false, false},
		"no AppArmor profile, and nobody to load it": {last(func(r *restoreScenario, _ func()) error {
			appArmorOn(r.t)
			machine.groups = func(context.Context, string) []string { return nil }
			personAtTerminal = func() bool { return true }
			return nil
		}), []string{"Run `cyfr up` again once they have\nEvery part is back and the " + declared}, ", and the stack is left stopped", false, false},
		"it does not start": {as("up", "x"), []string{"The restored stack did not start (", "); it is left stopped.\nThe " + declared + " and the next start takes it"}, "fix the cause and run 'cyfr up'", false, false},
		"the start is refused": {func(r *restoreScenario, _ func()) {
			r.engine.startErr = access.Refuse("compose_env_refused", map[string]string{"line": "3"})
		}, []string{"The restored stack did not start (Line 3 of `.env` does not read as Docker Compose reads it, so cyfr cannot read or change .env as compose would. Correct that line, then run the command again.); it is left stopped.\nThe " + declared}, "fix the cause and run 'cyfr up'", false, false},
		"it does not start, nor stop": {func(r *restoreScenario, _ func()) {
			r.engine.startErr = errors.New("no")
			at(" --no-deps ", func(r *restoreScenario, _ func()) { as("stop-all", "x")(r, nil) })(r, nil)
		}, []string{"The restored stack did not start (no), and ", "; stop it with 'cyfr down'.\nThe " + declared}, "fix the cause and run 'cyfr up'", false, false},
		"it starts on this machine alone": {func(r *restoreScenario, _ func()) {
			r.engine.startReceipt = startedLocalFor("start", "tailnet_not_joined", map[string]string{"started": "local"})
		}, []string{"This machine has not joined your tailnet, so Tailscale does not serve CYFR. Run `cyfr access browser tailnet`"}, "", false, false},
		"it is left stopped": {func(*restoreScenario, func()) {}, []string{"Declared restore " + testDeclared, "The stack is left stopped (--no-start); start it with 'cyfr up'.\n"}, "", true, true},
		"it runs":            {func(*restoreScenario, func()) {}, []string{"Declared restore " + testDeclared, "Restored the snapshot of release 0.8.0"}, "", false, true},
	}
	for says, refusal := range ownerRefusals(t) {
		ways["whose it is: "+says] = way{last(func(*restoreScenario, func()) error { return refusal }), []string{says, asItWas}, again, false, false}
	}
	ways["after one that was cut short"] = way{func(r *restoreScenario, stop func()) {
		r.edit(".env", string(barredText(r.t, r.live, r.dir)))
		last(func(*restoreScenario, func()) error { return errors.New("refused; nothing was changed") })(r, stop)
	}, []string{"refused" + asItWas + ". CYFR is as the restore that was cut short left it, and it stays barred from starting. Run `"}, "` again", false, false}

	for name, way := range ways {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			ctx, stop := context.WithCancel(context.Background())
			defer stop()
			way.does(r, stop)
			var out bytes.Buffer
			err := runRestore(ctx, r.dir, !way.noStart, &out, &out)
			told := out.String()
			if (err == nil) != way.fine {
				t.Fatalf("cyfr restore answered %v\n%s", err, told)
			}
			if err != nil {
				told = err.Error()
			}
			if !r.hasCall(profiles + "stop") {
				t.Fatalf("nothing was stopped:\n%s", told)
			}
			for _, want := range way.tells {
				if !strings.Contains(told, want) {
					t.Errorf("it does not say %q:\n%s", want, told)
				}
			}
			if !strings.HasSuffix(told, way.ends) {
				t.Errorf("it does not end with %q:\n%s", way.ends, told)
			}
			if said := saysNothingChanged.FindString(told + out.String()); said != "" {
				t.Errorf("it says %q of a stack that it stopped:\n%s", said, told)
			}
		})
	}
}

// dockerOf is an engine whose docker calls run through docker.
type dockerOf struct {
	stackEngine
	docker access.Docker
}

func (e dockerOf) Docker() access.Docker { return e.docker }

// The assurance goes with the words that lead to it, wherever it stands, and nothing
// else does; an error that has none is the same one.
func TestTheAssuranceGoesOnceTheStackIsStopped(t *testing.T) {
	for text, want := range map[string]string{
		"A is so. Nothing was changed. Do B":          "A is so. Do B",
		"A is so. Nothing was started or changed":     "A is so.",
		"A (it is. Nothing was changed.); C":          "A (it is.); C",
		"Nothing was changed. Do B":                   "Do B",
		"A is so; nothing was changed":                "A is so",
		"A is so, and nothing was changed: why":       "A is so: why",
		"A is so and nothing was changed":             "A is so",
		"A is so, so nothing was started or changed.": "A is so.",
		"Nothing was restored, and nothing changed":   "Nothing was restored, and nothing changed",
		"A is so, so nothing was started. Do B":       "A is so, so nothing was started. Do B",
	} {
		err := errors.New(text)
		got := sinceTheStop(err)
		if got.Error() != want || !errors.Is(got, err) || (got == err) != (text == want) {
			t.Errorf("of %q it is %q", text, got)
		}
	}
	if sinceTheStop(nil) != nil {
		t.Error("a restore that ended well fails")
	}
}
