// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
	"github.com/cyfr/codex/internal/config"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/scaffold"
)

// newInitProject makes the working directory, a directory of the test's
// own, CYFR's folder for a first run: the shipped .env.example in it, as
// a dev build's first run finds it once copied from a checkout.
func newInitProject(t *testing.T) string {
	t.Helper()
	template := readShippedTemplate(t)
	dir := t.TempDir()
	t.Chdir(dir)
	t.Setenv(folderVar, dir)
	if err := os.WriteFile(".env.example", []byte(template), 0644); err != nil {
		t.Fatal(err)
	}
	return dir
}

// projectEnv answers the .env of the working directory, which must exist.
func projectEnv(t *testing.T) *envFile {
	t.Helper()
	data, err := os.ReadFile(".env")
	if err != nil {
		t.Fatal(err)
	}
	return parseEnvFile(string(data))
}

// accessOf is the mode the working directory's .env holds.
func accessOf(t *testing.T) string {
	t.Helper()
	mode, _ := projectEnv(t).value("CYFR_BROWSER")
	return mode
}

// setupTokenOf is the setup token the working directory's .env holds,
// which must be 64 lowercase hexadecimal characters.
func setupTokenOf(t *testing.T) string {
	t.Helper()
	token, _ := projectEnv(t).value(setupTokenVar)
	if !regexp.MustCompile(`^[0-9a-f]{64}$`).MatchString(token) {
		t.Fatalf(".env's %s is %q, not 64 lowercase hexadecimal characters", setupTokenVar, token)
	}
	return token
}

// initThenPublic is a new CYFR's files from the first run, then made public at
// cyfr.example.com, with acmeEmail, by cyfr access: the engine's switch of
// its stopped stack.
func initThenPublic(ctx context.Context, acmeEmail string, out io.Writer) error {
	if err := initProject(ctx, initOptions{noPull: true}, nil, out, out); err != nil {
		return err
	}
	return runAccess(ctx, access.BrowserDomain, accessOptions{domain: "cyfr.example.com", acmeEmail: acmeEmail}, true, out)
}

// nothingWritten fails unless the working directory holds exactly names.
func nothingWritten(t *testing.T, names ...string) {
	t.Helper()
	entries, err := os.ReadDir(".")
	if err != nil {
		t.Fatal(err)
	}
	var got []string
	for _, e := range entries {
		got = append(got, e.Name())
	}
	slices.Sort(names)
	if !slices.Equal(got, names) {
		t.Errorf("the project holds %v, want %v alone", got, names)
	}
}

// notSetUpLine is the boot's line of a CYFR no one is set up on yet, as
// cyfr's log holds it.
const notSetUpLine = "[Cyfr] Not set up: no one is set up on this CYFR yet. Its first person, who administers it, opens the setup link.\n"

// newFirstRunScenario is a machine on which no CYFR is set up: CYFR's
// folder, the scenario's project, holds no compose file and no .env; the
// first run's download of a release is stood in for by one that lays the
// shipped docker-compose.yml and .env.example down; and the fake docker
// answers the cyfr the start brings up with the boot's line of no one set
// up yet. The machine has a display, so no ssh line follows the setup
// link.
func newFirstRunScenario(t *testing.T) *updateScenario {
	t.Helper()
	s := newUpdateScenario(t, shippedCompose(t), nil)
	for _, name := range []string{".env", "docker-compose.yml", "data"} {
		if err := os.RemoveAll(name); err != nil {
			t.Fatal(err)
		}
	}
	template, compose := readShippedTemplate(t), shippedCompose(t)
	fetchScaffold = func(string) (scaffoldRelease, error) {
		return releaseFiles{"docker-compose.yml": compose, ".env.example": []byte(template), scaffold.KeeperProfile: []byte("{}")}, nil
	}
	s.answer("ps.out", "c0ffee\n")
	s.answer("inspect.out", "2026-12-06T00:01:02.123456789Z\n")
	s.answer("logs.out", notSetUpLine)
	s.answer("logs.exit", "0")
	stubLauncher(t, true, nil)
	t.Cleanup(func() {
		for _, name := range []string{"no-pull", "enterprise", "force"} {
			_ = upCmd.Flags().Set(name, "false")
		}
	})
	return s
}

// releaseFiles is a release's files by name: Write lays each down in the
// working directory where no file is, as a release's Write(false) does.
type releaseFiles map[string][]byte

func (r releaseFiles) Managed() []string { return nil }
func (r releaseFiles) Check() error      { return nil }
func (r releaseFiles) File(name string) ([]byte, bool) {
	data, ok := r[name]
	return data, ok
}
func (r releaseFiles) Write(bool) error {
	for name, data := range r {
		if fileExists(name) {
			continue
		}
		if err := os.WriteFile(name, data, 0o644); err != nil {
			return err
		}
	}
	return nil
}

// firstUp is `cyfr up --no-pull` run as the cyfr process runs it, at a
// terminal when terminal, where the person types answers, a line each, and
// a read past them fails the test: it answers what it printed and its
// error.
func firstUp(t *testing.T, terminal bool, answers ...string) (string, error) {
	t.Helper()
	savedPerson := personAtTerminal
	t.Cleanup(func() { personAtTerminal = savedPerson })
	askTerminal = func() bool { return terminal }
	personAtTerminal = askTerminal
	askInput = typed(t, answers...)
	return runCommand(t, t.Context(), "up", "--no-pull")
}

// firstSetupLine is the line a first start gives the setup link of the CYFR at
// address on, with the setup token the working directory's .env holds.
func firstSetupLine(t *testing.T, address string) string {
	t.Helper()
	return "Open " + address + "/setup#" + setupTokenOf(t) + " to set up its first person.\n"
}

// typed is a terminal where the person types lines, each ended by Enter:
// a read past them fails the test.
func typed(t *testing.T, lines ...string) io.Reader {
	return bufio.NewReader(io.MultiReader(strings.NewReader(answersText(lines)), noInput{t}))
}

// cyfr up on a machine with no CYFR is the first run: at a terminal or
// with none, it sets CYFR up in its folder reached from this computer
// only, starts it and says the setup link at its private address. With no
// terminal it asks nothing (a read fails the test); at one, Enter at its
// one question, of another way in, makes no join and no switch.
func TestTheFirstRunStartsOnThisComputer(t *testing.T) {
	for _, terminal := range []bool{true, false} {
		t.Run(fmt.Sprint("terminal ", terminal), func(t *testing.T) {
			s := newFirstRunScenario(t)
			var answers []string
			if terminal {
				answers = []string{""}
			}
			out, err := firstUp(t, terminal, answers...)
			if err != nil {
				t.Fatalf("cyfr up: %v\n%s", err, out)
			}
			if accessOf(t) != access.BrowserNone || len(s.engine.joins) != 0 || len(s.engine.switches) != 0 || s.engine.starts != 1 {
				t.Errorf("the first run joined %v, switched %v, started %d times, reached as %s", s.engine.joins, s.engine.switches, s.engine.starts, accessOf(t))
			}
			if !strings.Contains(out, "  Prism on this computer: "+projectPrivate(t)+"/\n"+firstSetupLine(t, projectPrivate(t))) {
				t.Errorf("the first run did not start CYFR on this computer:\n%s", out)
			}
		})
	}
}

// cyfr init is no command.
func TestInitIsAnUnknownCommand(t *testing.T) {
	_, err := runCommand(t, t.Context(), "init")
	if err == nil || !strings.HasPrefix(err.Error(), `unknown command "init" for "cyfr"`) {
		t.Errorf("cyfr init answered %v", err)
	}
}

// A first run that ends before it writes anything leaves no folder where
// there was none: an interrupt at sudo's prompt for Docker's install, a
// refused password, an account outside the sudo group, a folder Docker
// cannot name a project after, an interrupt at sudo's prompt for the
// AppArmor profile. An interrupt exits 130.
func TestAFirstRunThatWritesNothingLeavesNoFolder(t *testing.T) {
	for _, c := range []struct {
		name, folder, input string
		set                 func(s *standIn)
		// said is in what the run printed or its error.
		said string
	}{
		{"an interrupt at sudo's prompt for Docker's install", "cyfr", "", func(*standIn) {}, goOn(dockerStoppedAtSudo, "cyfr up --no-pull")},
		{"a refused password", "cyfr", "", func(s *standIn) { s.authErr = errors.New("exit status 1") }, "The password was not accepted, so nothing was changed. Run `cyfr up --no-pull` again to try again"},
		{"an account outside the sudo group", "cyfr", "", func(s *standIn) { s.administrator, s.member = nil, []string{"users"} }, "Nothing was changed. Run `cyfr up --no-pull` again once they have"},
		{"a folder no project is named after", "__", "", func(s *standIn) { s.reachable, s.supported = true, false }, "Docker names it after the folder"},
		{"an interrupt at sudo's prompt for the AppArmor profile", "cyfr", "", func(s *standIn) { s.reachable, s.appArmor = true, true }, goOn(stoppedAtSudo, "cyfr up --no-pull")},
		{"an interrupt at sudo's prompt for Docker and the AppArmor profile", "cyfr", "", func(s *standIn) { s.appArmor = true }, goOn("Interrupted; neither Docker nor the AppArmor profile was installed, so nothing was changed.", "cyfr up --no-pull")},
	} {
		t.Run(c.name, func(t *testing.T) {
			useFakeEngine(t)
			s := standInPerson(t)
			c.set(s)
			absent := filepath.Join(t.TempDir(), c.folder)
			t.Setenv(folderVar, absent)
			t.Chdir(t.TempDir())
			t.Cleanup(func() { _ = upCmd.Flags().Set("no-pull", "false") })
			askTerminal = func() bool { return true }
			askInput = noInput{t}
			var out string
			var err error
			ctx := t.Context()
			interrupted := strings.HasPrefix(c.said, "Interrupted;")
			if interrupted {
				ctx = interruptAtSudo(t, &machine.authenticate)
			}
			out, err = runCommand(t, ctx, "up", "--no-pull")
			if said := fmt.Sprint(out, err); !strings.Contains(said, c.said) {
				t.Errorf("cyfr up printed\n%s\nand answered %v; want it to say %q", out, err, c.said)
			}
			if interrupted && ExitStatus(err) != exitInterrupted {
				t.Errorf("the interrupted first run exits %d, want %d", ExitStatus(err), exitInterrupted)
			}
			if _, err := os.Lstat(absent); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("the first run left CYFR's folder %s (%v)", absent, err)
			}
		})
	}
}

// A first run that installs no Docker itself, with no terminal or on a
// system other than Ubuntu 26.04, where Docker does not answer, an
// ordinary one and a hosting machine's alike, ends at once saying CYFR
// needs Docker, why, and what mends that cause, naming the command as
// given. A Docker that is absent is to be installed: on Ubuntu 26.04 that
// command at a terminal, which installs it, or the commands as root;
// elsewhere Docker's page. One installed that does not answer is never
// told to install it: on Ubuntu 26.04 it is given the commands it lacks,
// elsewhere its cause alone. It asks Docker nothing more, of another CYFR
// included, and leaves no folder.
func TestAFirstRunWithoutDockerSaysCYFRNeedsIt(t *testing.T) {
	const needs = "CYFR needs Docker on this machine: Docker is not installed here. Nothing was written. "
	absent := func(*standIn) {
		machine.dockerHere = func(context.Context) (bool, error) {
			return false, errors.New(`exec: "docker": executable file not found in $PATH`)
		}
		machine.refusal = func(context.Context) (access.DockerRefusal, string, bool) { return access.RefusalUnsaid, "", true }
	}
	for _, c := range []struct {
		name      string
		args      []string
		terminal  bool
		supported bool
		docker    func(*standIn)
		want      string
	}{
		{"ordinary, no terminal", []string{"up", "--no-pull"}, false, true, absent,
			needs + "Run `cyfr up --no-pull` at a terminal, which installs it, or run this as root first:\n  sudo sh -c 'apt-get update &&\n    apt-get install -y"},
		{"hosting, no terminal", []string{"up", "--no-pull", "--enterprise"}, false, true, absent,
			needs + "Run `cyfr up --enterprise --no-pull` at a terminal, which installs it, or run this as root first:\n  sudo sh -c 'apt-get update &&\n    apt-get install -y"},
		{"ordinary, no terminal, the AppArmor profile lacking too", []string{"up", "--no-pull"}, false, true, func(s *standIn) { absent(s); s.appArmor = true },
			needs + "Run `cyfr up --no-pull` at a terminal, which installs it, or run this as root first:\n  sudo sh -c 'apt-get update &&\n    apt-get install -y -o DPkg::Lock::Timeout=-1 --no-install-recommends docker.io docker-compose-v2 apparmor &&\n    systemctl enable --now docker &&\n    usermod -aG docker " + currentAccount(t) + "' &&\n  cyfr apparmor-profile | sudo sh -c 'cat > " + apparmor.Target(apparmor.ProfileName) + " && apparmor_parser -r -W " + apparmor.Target(apparmor.ProfileName) + "'"},
		{"hosting, another Linux at a terminal", []string{"up", "--no-pull", "--enterprise"}, true, false, absent,
			needs + "Install it (" + dockerEnginePage + "), then run `cyfr up --enterprise --no-pull` again"},
		{"installed and stopped, no terminal", []string{"up", "--no-pull"}, false, true, func(s *standIn) {
			s.installed = append(s.installed, dockerPackages...)
			s.member, s.process = []string{dockerGroup}, []string{dockerGroup}
			s.refused = "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?"
		}, "CYFR needs Docker on this machine: Docker does not answer this account: the Docker daemon is not reachable. Nothing was written. " +
			"Run `cyfr up --no-pull` at a terminal, which runs this as root itself, or run it as root first:\n  sudo sh -c 'systemctl enable --now docker'"},
		{"installed, outside the group, another Linux", []string{"up", "--no-pull"}, true, false, func(s *standIn) {
			s.refused = "permission denied while trying to connect to the Docker daemon socket at unix:///var/run/docker.sock"
		}, "CYFR needs Docker on this machine: Docker does not answer this account: this user may not use the Docker daemon. Nothing was written"},
	} {
		t.Run(c.name, func(t *testing.T) {
			useFakeEngine(t)
			s := standInMachine(t)
			s.supported = c.supported
			c.docker(s)
			folder := filepath.Join(t.TempDir(), "cyfr")
			t.Setenv(folderVar, folder)
			t.Chdir(t.TempDir())
			t.Cleanup(func() {
				_ = upCmd.Flags().Set("no-pull", "false")
				_ = upCmd.Flags().Set("enterprise", "false")
			})
			askTerminal = func() bool { return c.terminal }
			askInput = noInput{t}
			out, err := runCommand(t, t.Context(), c.args...)
			if err == nil || !strings.HasPrefix(err.Error(), c.want) {
				t.Errorf("cyfr %s printed\n%s\nand answered %v; want %q", strings.Join(c.args, " "), out, err, c.want)
			}
			if err != nil && strings.Contains(err.Error(), "install") && !strings.Contains(c.want, "install") {
				t.Errorf("an installed Docker was told to install it: %v", err)
			}
			if s.applied != nil || s.authenticated != 0 {
				t.Errorf("applied %q, asked sudo %d times", s.applied, s.authenticated)
			}
			if _, err := os.Lstat(folder); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("the first run left CYFR's folder %s (%v)", folder, err)
			}
		})
	}
}

// A first run on Ubuntu 26.04 at a terminal, on a machine that lacks
// Docker and the AppArmor profile built into this cyfr, goes to sudo once:
// one prompt, then under that login Docker's commands on the terminal and
// the profile's two with the profile as their input, one forgetting of the
// login; then it sets CYFR up and starts it, offering the profile no
// second time.
func TestAFirstRunLackingDockerAndTheProfileGoesToSudoOnce(t *testing.T) {
	m := standInMachine(t)
	m.appArmor, m.reachableAfter = true, true
	s := newFirstRunScenario(t)
	out, err := firstUp(t, true, "")
	if err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	if m.authenticated != 1 || len(m.applied) != 2 || m.forgotten != 1 {
		t.Fatalf("sudo asked %d times, ran %q, forgot %d times; want one prompt, two runs, one forgetting\n%s", m.authenticated, m.applied, m.forgotten, out)
	}
	if !slices.Contains(m.applied[0], "usermod -aG docker "+currentAccount(t)) || m.input[0] != nil {
		t.Errorf("the first run was %q with %d bytes of input, not Docker's commands on the terminal", m.applied[0], len(m.input[0]))
	}
	if !slices.Equal(m.applied[1], appArmorCommands(apparmor.ProfileName)) || !bytes.Equal(m.input[1], apparmor.Profile) {
		t.Errorf("the second run was %q, not the profile's two with the profile as their input", m.applied[1])
	}
	if n := strings.Count(out, passwordSentence); n != 1 {
		t.Errorf("the password sentence was said %d times:\n%s", n, out)
	}
	if s.engine.starts != 1 {
		t.Errorf("the first run started %d times:\n%s", s.engine.starts, out)
	}
}

// Started in another directory, with CYFR's folder not there yet, the
// first run makes the folder and sets CYFR up in it, and writes nothing
// where it was started.
func TestTheFirstRunMakesTheFolderItSetsCYFRUpIn(t *testing.T) {
	s := newFirstRunScenario(t)
	folder := filepath.Join(s.project, "made", "cyfr")
	t.Setenv(folderVar, folder)
	started := t.TempDir()
	t.Chdir(started)
	if out, err := firstUp(t, false); err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	for _, name := range []string{"docker-compose.yml", ".env"} {
		if !fileExists(filepath.Join(folder, name)) {
			t.Errorf("the first run wrote no %s in CYFR's folder %s", name, folder)
		}
	}
	if entries, _ := os.ReadDir(started); len(entries) != 0 {
		t.Errorf("the first run wrote %v in the directory it was started in", entries)
	}
	if s.engine.starts != 1 {
		t.Errorf("the first run started %d times", s.engine.starts)
	}
}

// A first run whose release files cannot be had, refused at their
// verification or not downloaded at all, ends there: it says what could
// not be fetched and what to do, exits non-zero, starts nothing, and
// leaves no folder a later cyfr up would take for a CYFR.
func TestAFirstRunWhoseFilesCannotBeHadStartsNothingAndLeavesNoFolder(t *testing.T) {
	for _, c := range []struct {
		name string
		err  error
		says string
	}{
		{"refused", fmt.Errorf("signature refused: %w", release.ErrUnverified), "failed verification, so nothing was extracted"},
		{"not downloaded", errors.New("checksums.txt: download https://example.invalid/checksums.txt: HTTP 503"), "could not be downloaded (checksums.txt: download https://example.invalid/checksums.txt: HTTP 503), so nothing was started. This is most often the network: check that this computer reaches github.com, then run `cyfr up` again"},
	} {
		t.Run(c.name, func(t *testing.T) {
			engine := useFakeEngine(t)
			absent := filepath.Join(t.TempDir(), "cyfr")
			t.Setenv(folderVar, absent)
			t.Chdir(t.TempDir())
			saved := fetchScaffold
			t.Cleanup(func() { fetchScaffold = saved })
			fetchScaffold = func(string) (scaffoldRelease, error) { return nil, c.err }
			askTerminal = func() bool { return false }
			t.Cleanup(func() { _ = upCmd.Flags().Set("no-pull", "false") })
			out, err := runCommand(t, t.Context(), "up", "--no-pull")
			if err == nil || ExitStatus(err) != exitFailure || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("the first run answered %v (exit %d), want it to say %q", err, ExitStatus(err), c.says)
			}
			if engine.starts != 0 || strings.Contains(out, "Next:") {
				t.Errorf("the first run started %d times and printed:\n%s", engine.starts, out)
			}
			if _, err := os.Lstat(absent); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("the first run left CYFR's folder %s (%v)", absent, err)
			}
		})
	}
}

// cyfr up where CYFR is set up adds the keys .env lacks, saying which,
// before it starts, and leaves a key .env holds as it is: a setup token
// taken out of .env is written anew, as the boot's notice of a spent
// setup link says.
func TestUpWhereCYFRIsSetUpAddsTheKeysEnvLacks(t *testing.T) {
	s := newFirstRunScenario(t)
	if out, err := firstUp(t, false); err != nil {
		t.Fatalf("the first run: %v\n%s", err, out)
	}
	token := setupTokenOf(t)
	base, _ := projectEnv(t).value(secretKeyBaseVar)
	if err := access.EditEnvFile(".env", nil, []string{setupTokenVar}); err != nil {
		t.Fatal(err)
	}
	out, err := firstUp(t, false)
	if err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	if again := setupTokenOf(t); again == token || !strings.HasPrefix(out, "Added to .env: "+setupTokenVar+".\n") {
		t.Errorf("cyfr up wrote the setup token %q (was %q) and printed:\n%s", again, token, out)
	}
	if kept, _ := projectEnv(t).value(secretKeyBaseVar); kept != base {
		t.Errorf("cyfr up rewrote %s", secretKeyBaseVar)
	}
	if s.engine.starts != 2 {
		t.Errorf("cyfr up started %d times in all:\n%s", s.engine.starts, out)
	}
}

// An existing .env is read as compose and the engine read it
// (access.ReadEnvValues): `export CYFR_BROWSER=none` says how the home is
// reached, a stack key spelled `export NAME=` is kept and never minted
// again beside it, and the port is the last assignment's.
func TestTheFirstRunReadsAnExistingEnvAsComposeDoes(t *testing.T) {
	newInitProject(t)
	useFakeEngine(t)
	const kept = "kept-secret-key-base-kept-secret-key-base-kept-secret-key-base-kept"
	env := "export CYFR_BROWSER=none\nexport " + secretKeyBaseVar + "=" + kept + "\nCYFR_PORT=4000\nCYFR_PORT: 4123\n"
	if err := os.WriteFile(".env", []byte(env), 0600); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	if err := firstRunHere(context.Background(), initOptions{noPull: true}, &out, &out); err != nil {
		t.Fatalf("the first run on %q: %v\n%s", env, err, out.String())
	}
	f := projectEnv(t)
	if v, _ := f.value(secretKeyBaseVar); v != kept || len(f.assignments(secretKeyBaseVar)) != 1 {
		t.Errorf("the first run rewrote the kept %s (now %q, on %d lines):\n%s", secretKeyBaseVar, v, len(f.assignments(secretKeyBaseVar)), f.String())
	}
	if !strings.HasPrefix(f.String(), env) {
		t.Errorf("the first run moved .env's own lines:\n%s", f.String())
	}
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	if got := cfg.Contexts["local"].URL; got != "http://127.0.0.1:4123" {
		t.Errorf("the local context is %s, want the port of .env's last assignment", got)
	}
}

// The CLI's local context and Prism's address are the loopback port the
// template names, and the first start's setup link is at it.
func TestTheFirstRunFollowsTheTemplatesPort(t *testing.T) {
	newFirstRunScenario(t)
	template := strings.Replace(readShippedTemplate(t), "\nCYFR_PORT=4000\n", "\nCYFR_PORT=4123\n", 1)
	if err := os.WriteFile(".env.example", []byte(template), 0644); err != nil {
		t.Fatal(err)
	}
	out, err := firstUp(t, false)
	if err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	if got := cfg.Contexts["local"].URL; got != "http://127.0.0.1:4123" {
		t.Errorf("the local context is %s, want the home's loopback port", got)
	}
	if !strings.HasSuffix(projectPrivate(t), ":4123") || !strings.Contains(out, "  Prism on this computer: "+projectPrivate(t)+"/\n"+firstSetupLine(t, projectPrivate(t))) {
		t.Errorf("the first run does not print the home's address and setup link at its port:\n%s", out)
	}
}

// A dev build fetches no scaffold, and says where its files come from: a
// repo checkout, or the checkout's own source development stack, never a
// bare `mix phx.server`, which runs no reagent.
func TestTheFirstRunOnADevBuildSaysWhereTheScaffoldComesFrom(t *testing.T) {
	const notice = "⚠  dev build — docker-compose.yml, Caddyfile, .env.example and the bundled\n" +
		"   scaffold (guides, wit/, aqua/) are only fetched for released\n" +
		"   versions. Copy those files from a repo checkout, or run the server from\n" +
		"   the checkout itself as CONTRIBUTING.md's \"Running from source\" says.\n"
	newInitProject(t)
	useFakeEngine(t)
	var out bytes.Buffer
	if err := firstRunHere(context.Background(), initOptions{noPull: true}, &out, &out); err != nil {
		t.Fatalf("the first run: %v\n%s", err, out.String())
	}
	if !strings.Contains(out.String(), "\n"+notice) {
		t.Errorf("a dev build's first run does not say where its scaffold comes from:\n%s", out.String())
	}
}

// A new CYFR made public through the access engine itself and this host's
// Docker: the engine's docker calls run through its watchdog re-exec,
// `cyfr internal docker-run`, which here is this test binary (TestMain),
// and the switch of the stopped stack writes the public head into .env.
func TestANewCYFRSwitchesThroughTheRealEngineAndHostDocker(t *testing.T) {
	requireCompose(t)
	newInitProject(t)
	holdShippedCompose(t)
	useRealEngine(t, nil)
	var out bytes.Buffer
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	if err := initThenPublic(ctx, "ops@example.com", &out); err != nil {
		t.Fatalf("the first run's files, then access browser domain: %v\n%s", err, out.String())
	}
	f := projectEnv(t)
	for k, want := range map[string]string{"CYFR_BROWSER": "domain", "CYFR_HOST": "cyfr.example.com", "CYFR_PUBLIC_URL": "https://cyfr.example.com", "CADDY_ACME_EMAIL": "ops@example.com"} {
		if got, _ := f.value(k); got != want {
			t.Errorf(".env's %s is %q, want %q", k, got, want)
		}
	}
	if _, err := os.Stat(".cyfr"); err != nil {
		t.Errorf("the engine kept no state under .cyfr/: %v", err)
	}
	if leftovers, _ := filepath.Glob(filepath.Join(".cyfr", "compose.resolved.*")); len(leftovers) != 0 {
		t.Errorf("the switch left %v", leftovers)
	}
	if _, err := os.Stat(filepath.Join(".cyfr", "journal.json")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("the switch left its journal (%v)", err)
	}
}

// A new .env gets a setup token of 32 random bytes in 64 lowercase
// hexadecimal characters, on one line, and the first run ends on the setup
// link at the new CYFR's address; cyfr up run again keeps the token as it
// is.
func TestTheFirstRunWritesTheSetupTokenAndPrintsTheSetupLink(t *testing.T) {
	newFirstRunScenario(t)
	out, err := firstUp(t, false)
	if err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	token := setupTokenOf(t)
	if n := len(projectEnv(t).assignments(setupTokenVar)); n != 1 {
		t.Errorf(".env assigns %s on %d lines, want one", setupTokenVar, n)
	}
	if !strings.Contains(out, firstSetupLine(t, projectPrivate(t))) {
		t.Errorf("the first run printed:\n%s\nwant the setup link", out)
	}
	if out, err := firstUp(t, false); err != nil {
		t.Fatalf("cyfr up again: %v\n%s", err, out)
	}
	if again, _ := projectEnv(t).value(setupTokenVar); again != token {
		t.Errorf("cyfr up run again changed the setup token from %q to %q", token, again)
	}
}

// A first run's CYFR has no browser address, and its ending says CYFR is
// running, then the next step: making its first person in the CYFR app,
// with the setup link and its code; then, on this machine's own terminal
// alone, its address on this computer and the setup link there, which
// over SSH open nothing where the person sits. Last it asks whether they
// want another way in, and Enter ends it there. So on a machine with a
// display or none.
func TestTheFirstRunEndsOnTheAppThenAsksForAnotherWayIn(t *testing.T) {
	for _, display := range []bool{true, false} {
		for _, remote := range []bool{false, true} {
			t.Run(fmt.Sprintf("display %v, over SSH %v", display, remote), func(t *testing.T) {
				s := newFirstRunScenario(t)
				l := serverLink(t)
				s.answer("rpc.out", linkText(l))
				stubLauncher(t, display, nil)
				saved := machine.remote
				t.Cleanup(func() { machine.remote = saved })
				machine.remote = func() bool { return remote }
				out, err := firstUp(t, true, "")
				if err != nil {
					t.Fatalf("cyfr up: %v\n%s", err, out)
				}
				l.Role, l.Secret = link.Setup, setupTokenOf(t)
				want := "CYFR is running.\n" +
					"\nNext: make yourself its first person\n" +
					"  1. On your own computer, get the CYFR app from https://github.com/cyfrworks/cyfr/releases\n" +
					"  2. " + linkSaid(t, linkLine, l.String())
				if !remote {
					want += "\n  Prism on this computer: " + projectPrivate(t) + "/\n" + firstSetupLine(t, projectPrivate(t))
				}
				want += "\nDo you want another way in?\n" +
					"  1. No, the app is enough (`cyfr access` asks again, any time)\n" +
					"  2. Tailscale, for your own devices\n" +
					"  3. A domain, for anyone who signs in, on this machine's ports 80 and 443\n" +
					"  4. My own proxy, such as nginx, which serves a domain\n" +
					"Tailscale, a domain or a proxy restarts CYFR; the CYFR app's link stays good.\n" +
					"Choose [1]: \nYour journey awaits in the CYFR app.\n"
				if !strings.HasSuffix(out, want) || remote && strings.Contains(out, ".localhost:") {
					t.Errorf("the first run ended:\n%s\nwant it to end:\n%s", out, want)
				}
			})
		}
	}
}

// firstRunHere is cyfr up's first run in the working directory, which is
// CYFR's folder.
func firstRunHere(ctx context.Context, o initOptions, out, errOut io.Writer) error {
	dir, err := os.Getwd()
	if err != nil {
		return err
	}
	return firstRun(ctx, dir, o, out, errOut)
}

// An interrupt during the first run's image pulls ends the first run: it
// says CYFR is set up and has not started and that cyfr up starts it,
// exits as an interruption and starts nothing. Run again, cyfr up keeps
// the files and keys as they are, and starts it.
func TestAnInterruptedFirstRunEndsAndCyfrUpGoesOnFromThere(t *testing.T) {
	s := newFirstRunScenario(t)
	s.answer("pull.block", "")
	askTerminal = func() bool { return true }
	askInput = noInput{t}
	ctx, interrupt := context.WithCancel(t.Context())
	defer interrupt()
	type ended struct {
		out string
		err error
	}
	done := make(chan ended, 1)
	go func() {
		out, err := runCommand(t, ctx, "up")
		done <- ended{out, err}
	}()
	for deadline := time.Now().Add(30 * time.Second); !slices.ContainsFunc(s.dockerLog(), func(call string) bool { return strings.HasPrefix(call, "pull ") }); {
		if time.Now().After(deadline) {
			t.Fatalf("the first run pulled nothing; docker was called with\n%s", strings.Join(s.dockerLog(), "\n"))
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded wait for the fake docker's first pull
	}
	interrupt()
	first := <-done
	if got := ExitStatus(first.err); got != exitInterrupted {
		t.Errorf("the interrupted first run exits %d (%v), want %d", got, first.err, exitInterrupted)
	}
	dir, _ := os.Getwd()
	if first.err == nil || first.err.Error() != "Interrupted. CYFR is set up in "+dir+" and has not started: run 'cyfr up' to start it." {
		t.Errorf("the interrupted first run ends with %v", first.err)
	}
	if s.engine.starts != 0 {
		t.Errorf("the interrupted first run started (%d starts):\n%s", s.engine.starts, first.out)
	}
	env, err := os.ReadFile(".env")
	if err != nil {
		t.Fatalf("the interrupted first run kept no .env: %v", err)
	}

	_ = os.Remove(filepath.Join(s.fake, "pull.block"))
	out, err := firstUp(t, true, "")
	if err != nil {
		t.Fatalf("cyfr up after the interrupt: %v\n%s", err, out)
	}
	if again, _ := os.ReadFile(".env"); !bytes.Equal(again, env) {
		t.Errorf("cyfr up after the interrupt changed .env:\n%s\nwas:\n%s", again, env)
	}
	started := "  Prism on this computer: " + projectPrivate(t) + "/\n" + firstSetupLine(t, projectPrivate(t))
	if !strings.Contains(out, started) || s.engine.starts != 1 {
		t.Errorf("cyfr up after the interrupt printed (%d starts):\n%s\nwant:\n%s", s.engine.starts, out, started)
	}
}

// The install script asks cyfr whether its folder holds a CYFR, and runs
// the first run only where the answer is no.
func TestCyfrAnswersWhetherItsFolderHoldsACYFR(t *testing.T) {
	newFirstRunScenario(t)
	for _, want := range []string{"no\n", "yes\n"} {
		out, err := runCommand(t, t.Context(), "internal", "folder-holds-cyfr")
		if err != nil || out != want {
			t.Fatalf("cyfr internal folder-holds-cyfr printed %q (%v), want %q", out, err, want)
		}
		if _, err := firstUp(t, false); err != nil {
			t.Fatalf("cyfr up: %v", err)
		}
	}
}

// A CYFR_FOLDER that cannot be looked at, under a file or under a folder
// this account cannot enter, is refused, naming the folder and why: cyfr
// up writes nothing anywhere, in the directory it was started in least of
// all, starts nothing, and the install script's question refuses too, so
// the script runs no first run.
func TestAFolderThatCannotBeLookedAtIsRefusedAndNothingIsWritten(t *testing.T) {
	for _, c := range []struct {
		name string
		make func(t *testing.T, base string) string
	}{
		{"under a file", func(t *testing.T, base string) string {
			f := filepath.Join(base, "afile")
			if err := os.WriteFile(f, nil, 0o644); err != nil {
				t.Fatal(err)
			}
			return filepath.Join(f, "cyfr")
		}},
		{"under a folder this account cannot enter", func(t *testing.T, base string) string {
			d := filepath.Join(base, "closed")
			if err := os.Mkdir(d, 0o000); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = os.Chmod(d, 0o755) })
			if _, err := os.Stat(filepath.Join(d, "cyfr")); err == nil || errors.Is(err, fs.ErrNotExist) {
				t.Skip("this account enters a folder of mode 0 (root)")
			}
			return filepath.Join(d, "cyfr")
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newFirstRunScenario(t)
			folder := c.make(t, t.TempDir())
			t.Setenv(folderVar, folder)
			started := t.TempDir()
			t.Chdir(started)
			out, err := firstUp(t, false)
			want := "cyfr cannot use CYFR's folder " + folder + " ("
			if err == nil || !strings.HasPrefix(err.Error(), want) || !strings.HasSuffix(err.Error(), "), so nothing was changed") {
				t.Errorf("cyfr up answered %v, want the refusal %q...\n%s", err, want, out)
			}
			if entries, _ := os.ReadDir(started); len(entries) != 0 || s.engine.starts != 0 {
				t.Errorf("cyfr up wrote %v in the directory it was started in and started %d times", entries, s.engine.starts)
			}
			answer, err := runCommand(t, t.Context(), "internal", "folder-holds-cyfr")
			if err == nil || !strings.HasPrefix(err.Error(), want) || answer != "Error: "+err.Error()+"\n" {
				t.Errorf("folder-holds-cyfr printed %q and answered %v, want the refusal", answer, err)
			}
		})
	}
}

// One answer says what CYFR's folder holds: a CYFR set up is its compose
// file and a .env that says how CYFR is reached. A folder with less, as a
// first run interrupted at its download leaves it, or a .env edited not to
// say how CYFR is reached, is a setup not finished: the install script's
// question says no, every command that needs a CYFR refuses with the one
// sentence that names it, cyfr down stops what runs or says nothing does,
// cyfr uninstall shows its plan, and cyfr up goes on with the first run.
func TestAnUnfinishedSetupIsNamedOnceAndCyfrUpGoesOnFromIt(t *testing.T) {
	for _, c := range []struct {
		name string
		env  bool
	}{
		{"the release's files and no .env", false},
		{"a .env that does not say how CYFR is reached", true},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newFirstRunScenario(t)
			if rel, err := fetchScaffold("0.0.0"); err != nil || rel.Write(false) != nil {
				t.Fatal(err)
			}
			if c.env {
				if _, err := firstUp(t, false); err != nil {
					t.Fatal(err)
				}
				if err := access.EditEnvFile(".env", nil, []string{"CYFR_BROWSER"}); err != nil {
					t.Fatal(err)
				}
			}
			dir, _ := os.Getwd()
			askTerminal = func() bool { return false }
			if out, err := runCommand(t, t.Context(), "internal", "folder-holds-cyfr"); err != nil || out != "no\n" {
				t.Errorf("folder-holds-cyfr printed %q (%v), want no", out, err)
			}
			want := "CYFR's setup in " + dir + " is not finished: run 'cyfr up' to finish it"
			for _, args := range [][]string{{"access", "status"}, {"backup"}, {"access", "link", "show"}} {
				_, err := runCommand(t, t.Context(), args...)
				if err == nil || err.Error() != want {
					t.Errorf("cyfr %s answered %v, want %q", strings.Join(args, " "), err, want)
				}
			}
			if out, err := runCommand(t, t.Context(), "down"); err != nil || out != "Stopping the CYFR server...\nNothing of CYFR runs. "+want+".\n" || !s.hasCall("ENGINE stop down") {
				t.Errorf("cyfr down answered %v, its stop called %v:\n%s", err, s.hasCall("ENGINE stop down"), out)
			}
			s.engine.status = access.Status{Containers: []access.Container{{Service: "cyfr", Name: "cyfr", State: "running"}}}
			if out, err := runCommand(t, t.Context(), "down"); err != nil || out != "Stopping the CYFR server...\nCYFR server stopped. "+want+".\n" {
				t.Errorf("cyfr down with cyfr running answered %v:\n%s", err, out)
			}
			s.engine.status = access.Status{}
			if _, err := runCommand(t, t.Context(), "uninstall"); err == nil || !strings.HasPrefix(err.Error(), "Nothing was removed: there is no terminal to confirm the uninstall on.") {
				t.Errorf("cyfr uninstall with no terminal answered %v, want its plan shown and nothing removed", err)
			}
			starts := s.engine.starts
			out, err := firstUp(t, true, "")
			if err != nil || s.engine.starts != starts+1 || accessOf(t) != access.BrowserNone {
				t.Errorf("cyfr up answered %v, started %d times and left CYFR reached as %q, want the first run finished and started:\n%s", err, s.engine.starts-starts, accessOf(t), out)
			}
		})
	}
}

// One computer holds one CYFR: where Docker holds another CYFR's stack, a
// first run, ordinary or a hosting machine's, is refused before it writes
// or asks anything, naming where that CYFR is, and where Docker cannot be
// asked, it says so and writes nothing. Docker is asked about the machine
// with the networks the release's compose file fixes, though the folder
// the first run would make does not exist yet.
func TestAFirstRunBesideAnotherCYFRWritesNothing(t *testing.T) {
	network := func(name, subnet string) string {
		return `{"Labels":{"com.docker.compose.project":"cyfr-old","com.docker.compose.network":"` + name + `"},"IPAM":{"Config":[{"Subnet":"` + subnet + `"}]}}`
	}
	for _, args := range [][]string{{"up", "--no-pull"}, {"up", "--no-pull", "--enterprise"}} {
		for _, c := range []struct {
			name, want string
			docker     func(s *updateScenario)
		}{
			{"another CYFR", "CYFR was not set up in {absent}: this computer already has a CYFR, in /home/ada/walk3, and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to /home/ada/walk3", func(s *updateScenario) {
				s.answer("network-ls-com.docker.compose.network.out", "n0\nn1\nn2\n")
				s.answer("network-inspect.out", network("default", "172.16.230.0/24")+"\n"+network("edge", "172.16.234.0/24")+"\n"+network("locus", "172.16.231.0/24")+"\n")
				s.answer("working-dir.out", "/home/ada/walk3\n")
			}},
			{"Docker not answering", "Docker could not be asked whether this computer holds another CYFR (Cannot connect to the Docker daemon. Is the docker daemon running?), so CYFR was not set up in {absent}", func(s *updateScenario) {
				s.answer("network-ls-com.docker.compose.network.err", "Cannot connect to the Docker daemon. Is the docker daemon running?\n")
				s.answer("network-ls-com.docker.compose.network.exit", "1")
			}},
		} {
			t.Run(strings.Join(args, " ")+", "+c.name, func(t *testing.T) {
				s := newFirstRunScenario(t)
				absent := filepath.Join(t.TempDir(), "cyfr")
				t.Setenv(folderVar, absent)
				c.docker(s)
				askTerminal = func() bool { return false }
				out, err := runCommand(t, t.Context(), args...)
				if want := strings.ReplaceAll(c.want, "{absent}", absent); err == nil || err.Error() != want {
					t.Errorf("the first run answered %v, want %q\n%s", err, want, out)
				}
				if _, err := os.Stat(absent); !errors.Is(err, fs.ErrNotExist) {
					t.Errorf("the refused first run made %s (%v)", absent, err)
				}
				if s.engine.starts != 0 {
					t.Errorf("CYFR started %d times", s.engine.starts)
				}
			})
		}
	}
}

// What of CYFR's folder and the CLI a person can remove is laid down again
// by cyfr up where CYFR is set up: .gitignore, data/ and aqua/, and the
// CLI's local context at the port .env names, made the current one where
// the current names none.
func TestUpLaysDownWhatAPersonRemovedOfTheFolder(t *testing.T) {
	newFirstRunScenario(t)
	if _, err := firstUp(t, false); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{".gitignore", "data", "aqua"} {
		if err := os.RemoveAll(name); err != nil {
			t.Fatal(err)
		}
	}
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	cfg.Contexts = map[string]*config.Context{"elsewhere": {URL: "https://cyfr.example.com"}}
	cfg.CurrentContext = "gone"
	if err := cfg.Save(); err != nil {
		t.Fatal(err)
	}
	if out, err := firstUp(t, false); err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	if got := read(t, ".gitignore"); got != projectGitignore {
		t.Errorf(".gitignore holds %q", got)
	}
	for _, name := range []string{"data", "aqua"} {
		if info, err := os.Stat(name); err != nil || !info.IsDir() {
			t.Errorf("cyfr up did not lay %s/ down again: %v", name, err)
		}
	}
	cfg, err = config.Load()
	if err != nil {
		t.Fatal(err)
	}
	if local := cfg.Contexts["local"]; local == nil || local.URL != "http://127.0.0.1:4000" || cfg.CurrentContext != "local" || cfg.Contexts["elsewhere"] == nil {
		t.Errorf("the CLI's contexts are %v, current %q, want local at http://127.0.0.1:4000 current and elsewhere kept", cfg.Contexts, cfg.CurrentContext)
	}
}
