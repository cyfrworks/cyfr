// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
	"github.com/cyfr/codex/internal/desktop"
	"github.com/cyfr/codex/internal/shell"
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
	notHeld     = "Locus runs under the AppArmor profile " + name + ", which this machine has not loaded.\n"
	loadCommand = "cyfr apparmor-profile | sudo sh -c 'cat > " + target + " && apparmor_parser -r -W " + target + "'"
)

// notLoaded is the refusal where nothing may ask: the one command, then
// again.
func notLoaded(again string) string {
	return "Locus runs under the AppArmor profile " + name + ", which this machine has not loaded, so nothing was started. " +
		"Run `" + loadCommand + "`, then run `" + again + "` again"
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
			shown := notHeld + "These commands load it, as root, the profile built into this cyfr as their input:\n  " + want[0] + "\n  " + want[1] + "\n" + passwordSentence + rootStepStop + "\n"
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
		if err == nil || err.Error() != "Nothing was changed. Run `cyfr up` again once they have" {
			t.Fatalf("answered %v\n%s", err, out)
		}
		if !strings.Contains(out, "\n  "+loadCommand+"\n") {
			t.Errorf("the account was not shown the one command for whoever administers the machine:\n%s", out)
		}
		if s.applied != nil || s.authenticated != 0 || strings.Contains(out, "(yes/no)") {
			t.Errorf("applied %q, sudo asked %d times, or the question was asked:\n%s", s.applied, s.authenticated, out)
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
	err := initProject(ctx, initOptions{}, nil, &out, &out)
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
		if _, err := ensureEnvFileKeys(".env"); err != nil {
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

// An update whose release's profile is loaded names it in .env at the
// switch and, once the stack is up, takes off the machine the profile .env
// named before.
func TestUpdateNamesItsProfileAndRetiresTheOld(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	if err := access.EditEnvFile(".env", map[string]string{appArmorEnv: olderName}, nil); err != nil {
		t.Fatal(err)
	}
	appArmorOn(t, olderName, name)
	var applied [][]string
	machine.passwordless = func() bool { return true }
	machine.apply = func(_ io.Writer, commands []string) error { applied = append(applied, commands); return nil }
	out, err := s.run(context.Background())
	if err != nil {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	if values, _ := access.ReadEnvValues(".env"); values[appArmorEnv] != name {
		t.Errorf(".env names %q after the update, want %q", values[appArmorEnv], name)
	}
	old := "/etc/apparmor.d/" + olderName
	if want := [][]string{{"apparmor_parser -R " + old, "rm " + old}}; !slices.EqualFunc(applied, want, slices.Equal) {
		t.Errorf("root ran %q, want the older profile's removal alone", applied)
	}
}

// cyfr restore refuses before the start, the restore declared.
func TestRestoreLoadsTheProfileBeforeItStarts(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	appArmorOn(t)
	personAtTerminal = func() bool { return false }
	_, err := r.restore(true)
	want := notLoaded("cyfr up") + "\nEvery part is back and the restore " + testDeclared + " is declared, and the stack is left stopped"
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
	if !strings.Contains(out, "It leaves, as they are:\n") || !strings.Contains(out, "\n  this machine's AppArmor profile "+olderName+", which every CYFR on it may share\n") {
		t.Errorf("the plan does not name the profile:\n%s", out)
	}
	remover := "sudo sh -c 'apparmor_parser -R /etc/apparmor.d/" + olderName + " && rm /etc/apparmor.d/" + olderName + "'"
	if !strings.HasSuffix(out, "  this machine's AppArmor profile "+olderName+", which every CYFR on it may share and this command removes:\n    "+remover+"\n") {
		t.Errorf("the uninstall did not end naming the profile and its removal:\n%s", out)
	}
	if slices.ContainsFunc(s.root, func(c string) bool { return strings.Contains(c, "apparmor") }) {
		t.Errorf("sudo ran %q", s.root)
	}
}

// A restored .env that names an AppArmor profile this machine has not
// loaded, as a later update's start takes the profile it replaced off the
// machine, is said before the restored stack starts, with the command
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
	want := "The restored .env names the AppArmor profile " + older + ", which this machine has not loaded: an update since the snapshot may have taken it off, and release 0.8.0's Locus services start only under it. Load it with release 0.8.0's cyfr (" + installScript + " | CYFR_VERSION=0.8.0 sh installs it):\n  " + fmt.Sprintf(loadAppArmorFormat, older) + "\n"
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

// The app's setup stopped by the AppArmor profile this machine lacks has
// made CYFR's folder by then, with its lock in it: it says nothing was
// started, which is so, and never that nothing was changed.
func TestSetupStoppedByTheAppArmorProfileSaysNothingWasStarted(t *testing.T) {
	useFakeEngine(t)
	s := standInPerson(t)
	s.reachable, s.appArmor = true, true
	personAtTerminal = func() bool { return false }
	t.Chdir(t.TempDir())
	dir := filepath.Join(t.TempDir(), "cyfr")
	err := setupProject(t.Context(), dir, func(string) {})
	if want := notLoaded("cyfr up"); err == nil || err.Error() != want || !strings.Contains(want, ", so nothing was started. ") {
		t.Errorf("the setup answered %v, want %q", err, want)
	}
	if info, err := os.Stat(dir); err != nil || !info.IsDir() {
		t.Errorf("the folder was not made (%v)", err)
	}
}

// The app's check of this computer names the profile it lacks and the one
// command that loads it, after Docker's own, whether Docker answers or not;
// where the machine holds it or needs none, it says nothing of it.
func TestTheProbeNamesTheAppArmorProfileThisMachineLacks(t *testing.T) {
	for name, c := range map[string]struct {
		set           func(s *standIn)
		answers, says bool
	}{
		"Docker answers":             {func(*standIn) {}, true, true},
		"Docker missing":             {func(*standIn) {}, false, true},
		"the machine holds it":       {func(s *standIn) { s.loaded = []string{apparmor.ProfileName} }, true, false},
		"AppArmor off":               {func(s *standIn) { s.appArmor = false }, true, false},
		"another Linux":              {func(s *standIn) { s.supported = false }, true, false},
		"macOS":                      {func(s *standIn) { s.system = "darwin" }, true, false},
		"Windows":                    {func(s *standIn) { s.system = "windows" }, true, false},
		"an older profile held only": {func(s *standIn) { s.loaded = []string{olderName} }, true, true},
	} {
		t.Run(name, func(t *testing.T) {
			s := standInPerson(t)
			s.appArmor, s.reachable, s.refused = true, c.answers, noDaemon
			c.set(s)
			askInput = noInput{t}
			var out bytes.Buffer
			in, held := io.Pipe()
			defer held.Close()
			_ = runSetupWork(t.Context(), in, &out, []string{workProbe})
			var m workMessage
			if err := json.Unmarshal(out.Bytes(), &m); err != nil {
				t.Fatalf("the probe said %q", out.String())
			}
			if m.Ready != c.answers || (m.Profile != "") != c.says || slices.Contains(m.Commands, loadAppArmor) != c.says {
				t.Fatalf("the probe answered %+v", m)
			}
			if want := len(m.Commands) - 1; c.says && (m.Profile != appArmorProfileMissing || m.Commands[want] != loadAppArmor || (want > 0) == c.answers) {
				t.Errorf("the probe answered %+v, want Docker's commands, then the profile's", m)
			}
			if s.applied != nil || s.authenticated != 0 {
				t.Errorf("the probe ran %q and asked sudo %d times", s.applied, s.authenticated)
			}
		})
	}
}

// What the probe says of the profile reaches the page: the app's answer to
// the page's own question, over HTTP, through setup's work's message.
func TestTheAppsAnswerCarriesTheProfileToThePage(t *testing.T) {
	s := standInPerson(t)
	s.appArmor, s.reachable = true, true
	workHere(t)
	svc := newDesktopService(t.Context(), t.TempDir(), t.TempDir(), func(desktop.Message) {})
	r := httptest.NewRequestWithContext(t.Context(), http.MethodPost, shell.Origin+"/bootstrap/docker", strings.NewReader("{}"))
	r.Header.Set("Origin", shell.Origin)
	r.Header.Set("Content-Type", "application/json")
	r.Header.Set(desktop.RunHeader, svc.Token)
	w := httptest.NewRecorder()
	svc.ServeHTTP(w, r)
	// The names chooser.js reads (checked).
	var got struct {
		Docker map[string]any `json:"docker"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil || w.Code != http.StatusOK {
		t.Fatalf("the app answered %d %s (%v)", w.Code, w.Body, err)
	}
	want := map[string]any{"ready": true, "profile": appArmorProfileMissing, "commands": []any{loadAppArmor}}
	if !reflect.DeepEqual(got.Docker, want) {
		t.Errorf("the page is given %v, want %v", got.Docker, want)
	}
}
