// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package cmd

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
)

// A profile a project folder or the machine may hold that is not this
// cyfr's, and what cyfr says and runs.
const (
	olderAppArmor = "abi <abi/4.0>,\nprofile cyfr-locus {}\n"
	olderName     = "cyfr-locus-aaaaaaaaaaaa"
)

var (
	name        = apparmor.ProfileName
	target      = "/etc/apparmor.d/" + name
	notHeld     = "The part of CYFR that runs reagents and programs needs the AppArmor profile " + name + ", which is not loaded on this machine.\n"
	loadCommand = "cyfr apparmor-profile | sudo sh -c 'cat > " + target + " && apparmor_parser -r -W " + target + "'"
)

// notLoaded is the refusal where nothing may ask: the one command, then
// again.
func notLoaded(again string) string {
	return "The part of CYFR that runs reagents and programs needs the AppArmor profile " + name + ", which is not loaded on this machine, so nothing was started. Run `" + loadCommand + "`, then run `" + again + "` again"
}

// appArmorOn makes the machine the tests stand on, its own seams kept, an
// Ubuntu 26.04 whose kernel enforces AppArmor and holds the profiles named
// loaded, until t ends.
func appArmorOn(t *testing.T, loaded ...string) {
	t.Helper()
	saved, savedPerson := machine, personAtTerminal
	t.Cleanup(func() { machine, personAtTerminal = saved, savedPerson })
	machine.system = func() string { return "linux" }
	machine.supported = func() bool { return true }
	machine.appArmor = func() bool { return true }
	machine.appArmorLoaded = func(n string) (bool, bool) { return slices.Contains(loaded, n), true }
}

func ensure(t *testing.T) (string, error) {
	t.Helper()
	var out bytes.Buffer
	err := ensureAppArmor(context.Background(), &out, "cyfr up")
	return out.String(), err
}

// Another system, another Linux, AppArmor off, a container that sees no
// host's policy, and a kernel that holds this cyfr's profile by its name
// ask nothing and change nothing, at a terminal that would answer yes: the
// keeper's boot proves what a container runs under.
func TestAppArmorLeavesAMachineAlone(t *testing.T) {
	for name, set := range map[string]func(s *standIn){
		"another system":        func(s *standIn) { s.system = "darwin" },
		"another Linux":         func(s *standIn) { s.supported = false },
		"AppArmor off":          func(s *standIn) { s.appArmor = false },
		"a container":           func(s *standIn) { s.hidden = true },
		"this profile is there": func(s *standIn) { s.loaded = []string{olderName, apparmor.ProfileName} },
	} {
		t.Run(name, func(t *testing.T) {
			s := standInPerson(t)
			s.appArmor = true
			set(s)
			out, err := ensure(t)
			if err != nil || out != "" || s.applied != nil || s.authenticated != 0 {
				t.Fatalf("err %v, applied %q, sudo asked %d times, out %q", err, s.applied, s.authenticated, out)
			}
		})
	}
}

// At a terminal on Ubuntu 26.04, a kernel that holds no profile of this
// name, an older one's included, is shown the two commands, asked nothing,
// and they run through one sudo after its own prompt with the profile
// built into cyfr as their input, under its name, whatever a project
// folder holds; the login is forgotten after.
func TestAppArmorLoadsThroughOneSudo(t *testing.T) {
	for name, loaded := range map[string][]string{"none": nil, "an older one": {olderName}} {
		t.Run(name, func(t *testing.T) {
			t.Chdir(t.TempDir())
			if err := os.WriteFile("cyfr-locus.apparmor", []byte(olderAppArmor), 0o644); err != nil {
				t.Fatal(err)
			}
			s := standInPerson(t)
			s.appArmor, s.loaded = true, loaded
			askInput = strings.NewReader("")
			out, err := ensure(t)
			if err != nil {
				t.Fatalf("ensure: %v\n%s", err, out)
			}
			want := []string{"cat > " + target, "apparmor_parser -r -W " + target}
			if len(s.applied) != 1 || !slices.Equal(s.applied[0], want) || !bytes.Equal(s.input[0], apparmor.Profile) {
				t.Fatalf("applied %q with %d bytes, want one sudo of %q with the profile built into cyfr", s.applied, len(s.input), want)
			}
			if s.authenticated != 1 || s.forgotten != 1 {
				t.Errorf("sudo asked %d times and forgot %d times, want once each", s.authenticated, s.forgotten)
			}
			shown := notHeld + "These commands load it as root. They read the profile from the cyfr command:\n  " + want[0] + "\n  " + want[1] + "\n" + passwordSentence + rootStepStop + "\n"
			if out != shown {
				t.Errorf("printed:\n%s\nwant\n%s", out, shown)
			}
		})
	}
}

// A load root refuses, a profile the parser rejects among them, is said to
// the person, and nothing starts.
func TestAppArmorSaysALoadThatFailed(t *testing.T) {
	s := standInPerson(t)
	s.appArmor, s.applyErr = true, fs.ErrPermission
	out, err := ensure(t)
	if want := "Loading the AppArmor profile " + name + " failed, so nothing was changed. Fix what is shown above, then run `cyfr up` again"; err == nil || err.Error() != want {
		t.Fatalf("answered %v, want %q\n%s", err, want, out)
	}
}

// An interrupt at sudo's own prompt, and an account outside the sudo and
// admin groups, leave the profile not loaded; the account outside is
// never asked for a password.
func TestAppArmorStoppedLoadsNothing(t *testing.T) {
	t.Run("an interrupt at sudo's prompt", func(t *testing.T) {
		s := standInPerson(t)
		s.appArmor = true
		ctx := interruptAtSudo(t, &machine.authenticate)
		var out bytes.Buffer
		err := ensureAppArmor(ctx, &out, "cyfr up")
		wantInterrupted(t, err, goOn(stoppedAtSudo, "cyfr up"))
		if s.applied != nil || s.forgotten != 1 {
			t.Errorf("applied %q, forgot sudo's login %d times, want nothing applied and once\n%s", s.applied, s.forgotten, out.String())
		}
	})
	t.Run("outside the groups", func(t *testing.T) {
		s := standInPerson(t)
		s.appArmor, s.administrator = true, nil
		out, err := ensure(t)
		if err == nil || err.Error() != "Nothing was changed. Run `cyfr up` again afterwards" {
			t.Fatalf("answered %v\n%s", err, out)
		}
		want := notHeld + "Your account, " + currentAccount(t) + ", is not in the sudo or admin group, so cyfr cannot run commands as root. Ask an administrator of this machine to install the cyfr command for their own account, then run this:\n  " + loadCommand + "\n"
		if out != want {
			t.Errorf("printed:\n%s\nwant:\n%s", out, want)
		}
		if s.applied != nil || s.authenticated != 0 {
			t.Errorf("applied %q, sudo asked %d times", s.applied, s.authenticated)
		}
	})
}

// With no terminal, nothing is asked or run: the refusal is one sentence
// naming the one command that loads the profile, an older one held or not.
func TestAppArmorRefusesWhereItCannotAsk(t *testing.T) {
	s := standInPerson(t)
	s.appArmor, s.loaded = true, []string{olderName}
	personAtTerminal = func() bool { return false }
	out, err := ensure(t)
	if want := notLoaded("cyfr up"); err == nil || err.Error() != want {
		t.Fatalf("answered %v, want %q", err, want)
	}
	if out != "" || s.applied != nil || s.authenticated != 0 {
		t.Errorf("applied %q, sudo asked %d times, printed %q", s.applied, s.authenticated, out)
	}
}

// What root runs is found by no program of the person's PATH: the real
// loader, through a stand-in sudo that keeps the environment, with an sh, a
// cat and an apparmor_parser planted ahead on PATH, runs none of them, and
// the real cat writes the profile's bytes.
func TestTheLoaderRunsNothingOfThePersonsPATH(t *testing.T) {
	if _, err := os.Stat("/etc/apparmor.d"); err != nil {
		t.Skip("this machine has no /etc/apparmor.d to name the load's file under")
	}
	planted, marks, out := t.TempDir(), t.TempDir(), filepath.Join(t.TempDir(), "profile")
	for _, program := range []string{"sh", "cat", "apparmor_parser"} {
		script := fmt.Sprintf("#!/bin/sh\necho ran > %s/%s\n", marks, program)
		if err := os.WriteFile(filepath.Join(planted, program), []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(planted, "sudo"), []byte("#!/bin/sh\nexec \"$@\"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", planted+string(os.PathListSeparator)+os.Getenv("PATH"))
	// The load's file, named under /etc/apparmor.d, resolves to one this
	// test may write; the parser, not root here, refuses to load it.
	_ = realMachine.applyInput(appArmorCommands("../.."+out), apparmor.Profile)
	if ran, _ := os.ReadDir(marks); len(ran) != 0 {
		t.Fatalf("root ran programs of the person's PATH: %v", ran)
	}
	if got, err := os.ReadFile(out); err != nil || !bytes.Equal(got, apparmor.Profile) {
		t.Fatalf("the load wrote %d bytes (%v), want the profile's %d", len(got), err, len(apparmor.Profile))
	}
}

// `cyfr apparmor-profile` prints the profile built into cyfr, whole, under
// its name.
func TestAppArmorProfilePrintsTheProfile(t *testing.T) {
	out, err := runCommand(t, context.Background(), "apparmor-profile")
	if err != nil || out != string(apparmor.Profile) || !strings.Contains(out, "profile "+name+" flags=") {
		t.Fatalf("answered %v, printed %d bytes, want the %d of the profile under %s", err, len(out), len(apparmor.Profile), name)
	}
}

// The command cyfr names is the keeper's: one sentence, two modules.
func TestTheLoadCommandIsTheKeepers(t *testing.T) {
	source, err := os.ReadFile("../../locus/keeper/internal/stage/confinement_linux.go")
	if err != nil {
		t.Fatal(err)
	}
	m := regexp.MustCompile("(?m)^const LoadProfile = \"(.*)\"$").FindSubmatch(source)
	if m == nil || string(m[1]) != loadAppArmorFormat || loadAppArmor != loadCommand {
		t.Fatalf("the keeper names %q, cyfr %q", m, loadAppArmorFormat)
	}
}

// The first run loads the profile before it writes anything: one stopped
// at sudo's prompt keeps the folder as it was.
func TestInitLoadsBeforeItWritesAnything(t *testing.T) {
	dir := newInitProject(t)
	useFakeEngine(t)
	s := standInPerson(t)
	s.appArmor = true
	ctx := interruptAtSudo(t, &machine.authenticate)
	before, _ := os.ReadDir(dir)
	var out bytes.Buffer
	err := initProject(ctx, initOptions{}, &out, &out)
	wantInterrupted(t, err, goOn(stoppedAtSudo, "cyfr up"))
	if after, _ := os.ReadDir(dir); len(after) != len(before) {
		t.Errorf("init stopped at sudo wrote %v, where the folder held %v", after, before)
	}
}

// A .env that names no profile gains the one built into this cyfr, as a
// key it lacks; one that names another release's keeps it, since only
// cyfr update changes it, with the images it names (a start by cyfr up
// under this cyfr's profile would leave the older keeper refusing its
// boot).
func TestTheKeysAddedNameTheProfileOnlyWhereEnvNamesNone(t *testing.T) {
	newInitProject(t)
	for _, c := range []struct{ held, want string }{{"", name}, {appArmorEnv + "=\n", name}, {appArmorEnv + "=" + olderName + "\n", olderName}} {
		if err := os.WriteFile(".env", []byte("CYFR_BROWSER=none\nCYFR_PORT=4000\n"+c.held), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := ensureEnvKeys(); err != nil {
			t.Fatal(err)
		}
		if values, _ := access.ReadEnvValues(".env"); values[appArmorEnv] != c.want {
			t.Errorf("over %q, .env names %q, want %q", c.held, values[appArmorEnv], c.want)
		}
	}
}

// cyfr up refuses before it takes the lock, whose recovery may start the
// stack.
func TestUpLoadsTheProfileBeforeAnythingStarts(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	appArmorOn(t, olderName)
	personAtTerminal = func() bool { return false }
	err := runUp(context.Background(), &bytes.Buffer{}, false)
	if want := notLoaded("cyfr up"); err == nil || err.Error() != want {
		t.Fatalf("cyfr up answered %v, want %q", err, want)
	}
	if log := s.log(); log != nil {
		t.Errorf("cyfr up went on past the refusal:\n%s", strings.Join(log, "\n"))
	}
}

// cyfr update loads the release's profile before it changes anything:
// one stopped at sudo's prompt keeps the running stack, its release and
// its .env, and names the command as typed, the release it named among
// it, the program step's handover included.
func TestUpdateLoadsBeforeItStops(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	appArmorOn(t, olderName)
	machine.groups = func(context.Context, string) []string { return []string{"sudo"} }
	machine.terminal = func() bool { return true }
	personAtTerminal = func() bool { return true }
	ctx := interruptAtSudo(t, &machine.authenticate)
	env, _ := os.ReadFile(".env")
	_, err := runCommand(t, ctx, "update", "--continue-as", testVersion, "--version", testVersion, "--yes")
	wantInterrupted(t, err, goOn(stoppedAtSudo, "cyfr update --version="+testVersion+" --yes"))
	if s.hasCall("ENGINE hold") || s.hasCall(profiles+"stop") || s.hasCall("SCAFFOLD WRITE") {
		t.Errorf("update changed the stack before the offer:\n%s", strings.Join(s.log(), "\n"))
	}
	if now, _ := os.ReadFile(".env"); !bytes.Equal(now, env) {
		t.Errorf("update changed .env before the offer:\n%s", now)
	}
}

// An update whose release's profile is loaded names it in .env at the switch and,
// once the stack is up, names the profile .env named before with the command that
// removes it: another CYFR on the machine may run under it, so root removes
// nothing. Of a profile that is none of CYFR's, a person's own, nothing is said.
func TestUpdateNamesItsProfileAndLeavesTheOld(t *testing.T) {
	for _, old := range append([]string{olderName}, notCYFRs...) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		if err := access.EditEnvFile(".env", map[string]string{appArmorEnv: old}, nil); err != nil {
			t.Fatal(err)
		}
		appArmorOn(t, old, name)
		machine.passwordless = func() bool { return true }
		machine.apply = func(_ io.Writer, commands []string) error {
			t.Errorf("over %s root ran %q", old, commands)
			return nil
		}
		out, err := s.run(context.Background())
		if err != nil {
			t.Fatalf("over %s the update answered %v\n%s", old, err, out)
		}
		if values, _ := access.ReadEnvValues(".env"); values[appArmorEnv] != name {
			t.Errorf(".env names %q after the update, want %q", values[appArmorEnv], name)
		}
		says := "This CYFR no longer uses the AppArmor profile " + old + ". Another CYFR on this machine may. If none does, this command removes it:\n  sudo sh -c 'apparmor_parser -R /etc/apparmor.d/" + old + " && rm /etc/apparmor.d/" + old + "'\n"
		if old == olderName && !strings.Contains(out, says) || old != olderName && strings.Contains(out, "apparmor_parser") {
			t.Errorf("over %s the update says\n%s", old, out)
		}
	}
}

// notCYFRs are names of profiles that are none of CYFR's.
var notCYFRs = []string{"usr.sbin.mysqld", "docker-default", "cyfr-locus-mine", olderName + "x", "../apparmor.d/" + olderName}

// Nor does an uninstall give the command that removes such a profile, or a restore
// the one that writes over it.
func TestAProfileThatIsNotCYFRsIsLeftAlone(t *testing.T) {
	for _, theirs := range notCYFRs {
		s := newUninstallScenario(t)
		if err := os.WriteFile(filepath.Join(s.dir, ".env"), []byte("CYFR_BROWSER=none\n"+appArmorEnv+"="+theirs+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		machine.system = func() string { return "linux" }
		machine.appArmorLoaded = func(n string) (bool, bool) { return n == theirs, true }
		if out, err := s.run(true); err != nil || strings.Contains(out, "AppArmor") {
			t.Errorf("with %s cyfr uninstall answered %v\n%s", theirs, err, out)
		}
	}
	for _, theirs := range notCYFRs {
		appArmorOn(t, apparmor.ProfileName)
		t.Chdir(t.TempDir())
		if err := os.WriteFile(".env", []byte(appArmorEnv+"="+theirs+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		var out bytes.Buffer
		if restoredAppArmor(&out, "0.8.0"); out.Len() > 0 {
			t.Errorf("with %s a restore says %s", theirs, out.String())
		}
	}
}

// cyfr restore refuses before the start, the restore declared.
func TestRestoreLoadsTheProfileBeforeItStarts(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	appArmorOn(t)
	personAtTerminal = func() bool { return false }
	_, err := r.restore(true)
	want := notLoaded("cyfr up") + "\nEverything is restored (" + testDeclared + "), and CYFR is left stopped"
	if err == nil || err.Error() != want {
		t.Fatalf("restore answered %v, want %q", err, want)
	}
	if r.hasCall("ENGINE start") || r.hasCall(profiles+"up") {
		t.Errorf("the restore started the stack:\n%s", strings.Join(r.log(), "\n"))
	}
}

// cyfr access refuses before the lock and the switch that starts the
// stack, naming the command as typed, its flags among it.
func TestAccessLoadsTheProfileBeforeItSwitches(t *testing.T) {
	s := newAccessProject(t)
	appArmorOn(t)
	personAtTerminal = func() bool { return false }
	_, err := runCommand(t, t.Context(), "access", "browser", "domain", "--domain", "cyfr.example.com", "--acme-email", "ops@example.com", "--yes")
	if want := notLoaded("cyfr access browser --acme-email=ops@example.com --domain=cyfr.example.com --yes domain"); err == nil || err.Error() != want {
		t.Fatalf("cyfr access answered %v, want %q", err, want)
	}
	if s.locks != 0 || len(s.switches) != 0 {
		t.Errorf("cyfr access took the lock %d times and switched %v", s.locks, s.switches)
	}
}

// The profile is the machine's, which every CYFR on it may share: the
// uninstall leaves the one .env names, runs nothing of it as root, and
// names it and the command that removes it, before it asks and at its end.
func TestUninstallLeavesTheAppArmorProfile(t *testing.T) {
	s := newUninstallScenario(t)
	if err := os.WriteFile(filepath.Join(s.dir, ".env"), []byte("CYFR_BROWSER=none\n"+appArmorEnv+"="+olderName+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	machine.system = func() string { return "linux" }
	machine.appArmorLoaded = func(n string) (bool, bool) { return n == olderName, true }
	out, err := s.run(true)
	if err != nil {
		t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
	}
	if !strings.Contains(out, "It leaves these as they are:\n") || !strings.Contains(out, "\n  the AppArmor profile "+olderName+", which another CYFR on this machine may use\n") {
		t.Errorf("the plan does not name the profile:\n%s", out)
	}
	remover := "sudo sh -c 'apparmor_parser -R /etc/apparmor.d/" + olderName + " && rm /etc/apparmor.d/" + olderName + "'"
	if !strings.HasSuffix(out, "  the AppArmor profile "+olderName+", which another CYFR on this machine may use and this command removes:\n    "+remover+"\n") {
		t.Errorf("the uninstall did not end naming the profile and its removal:\n%s", out)
	}
	if slices.ContainsFunc(s.root, func(c string) bool { return strings.Contains(c, "apparmor") }) {
		t.Errorf("sudo ran %q", s.root)
	}
}

// A restored .env that names an AppArmor profile of CYFR's this machine has not
// loaded, as one that was removed since the backup, is said before the restored stack starts, with the command
// that loads it through the restored release's own cyfr.
func TestRestoreSaysHowToLoadTheRestoredReleasesProfile(t *testing.T) {
	appArmorOn(t, apparmor.ProfileName)
	const older = "cyfr-locus-0123456789ab"
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		s.edit(".env", scenarioEnv+appArmorEnv+"="+older+"\n")
	})
	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	want := "The restored .env names the AppArmor profile " + older + ", which is not loaded on this machine: it may have been removed since the backup. Without it, release 0.8.0 cannot run reagents and programs. Load it with the cyfr command of release 0.8.0 (" + installScript + " | CYFR_VERSION=0.8.0 sh installs it):\n  " + fmt.Sprintf(loadAppArmorFormat, older) + "\n"
	if !strings.Contains(out, want+"Starting release 0.8.0...\n") {
		t.Errorf("the restore did not say, before its start, %q:\n%s", want, out)
	}
}

// Every cyfr command the profile's header names is one this cyfr has: the
// header tells root which command installs the profile.
func TestTheProfilesHeaderNamesCommandsThatExist(t *testing.T) {
	var named []string
	for _, line := range strings.Split(string(apparmor.Profile), "\n") {
		if !strings.HasPrefix(line, "#") {
			continue
		}
		for _, m := range regexp.MustCompile("`cyfr ([a-z][a-z-]*)`").FindAllStringSubmatch(line, -1) {
			named = append(named, m[1])
		}
	}
	if len(named) == 0 {
		t.Fatal("the profile's header names no command that installs it")
	}
	for _, name := range named {
		if c, _, err := rootCmd.Find([]string{name}); err != nil || c.Name() != name {
			t.Errorf("the profile's header names `cyfr %s`, which is no command", name)
		}
	}
}
