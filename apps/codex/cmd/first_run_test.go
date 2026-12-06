// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/config"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/scaffold"
	"github.com/cyfr/codex/internal/version"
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
// terminal whose input is answers when terminal: it answers what it printed
// and its error.
func firstUp(t *testing.T, terminal bool, answers string) (string, error) {
	t.Helper()
	askTerminal = func() bool { return terminal }
	if terminal {
		askInput = strings.NewReader(answers)
	} else {
		askInput = noInput{t}
	}
	return runCommand(t, t.Context(), "up", "--no-pull")
}

// firstSetupLine is the line a first start gives the setup link of the CYFR at
// address on, with the setup token the working directory's .env holds.
func firstSetupLine(t *testing.T, address string) string {
	t.Helper()
	return "\nOpen " + address + "/setup#" + setupTokenOf(t) + " to set up its first person.\n"
}

// reachQuestion is the first run's question of how CYFR is reached.
const reachQuestion = "Where will you open CYFR?\n"

// At a terminal, cyfr up on a machine with no CYFR is the first run: it
// sets CYFR up in its folder, asks how it is reached, and, answered this
// computer only, switches nothing, starts it and ends on the setup link at
// its private address.
func TestTheFirstRunAnsweredThisComputerOnlyStartsAndPrintsTheSetupLink(t *testing.T) {
	s := newFirstRunScenario(t)
	out, err := firstUp(t, true, "2\n")
	if err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	if !strings.Contains(out, reachQuestion) {
		t.Errorf("the first run did not ask how CYFR is reached:\n%s", out)
	}
	if got := accessOf(t); got != access.BrowserNone {
		t.Errorf("the CYFR is reached as %s, want none", got)
	}
	if len(s.engine.joins) != 0 || len(s.engine.switches) != 0 || s.engine.starts != 1 {
		t.Errorf("the first run joined %v, switched %v and started %d times; want one start alone", s.engine.joins, s.engine.switches, s.engine.starts)
	}
	started := "CYFR server started.\n  Prism on this computer: " + projectPrivate(t) + "/\n" + firstSetupLine(t, projectPrivate(t))
	if !strings.Contains(out, started) || strings.Index(out, reachQuestion) > strings.Index(out, started) {
		t.Errorf("the first run printed:\n%s\nwant, after the question:\n%s", out, started)
	}
}

// Answered with Enter, the first run takes the first answer, Tailscale: it
// begins the tailnet join, printing its approval link, before the start,
// and starts CYFR at its tailnet address.
func TestTheFirstRunsDefaultJoinsTheTailnet(t *testing.T) {
	s := newFirstRunScenario(t)
	out, err := firstUp(t, true, "\n")
	if err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	if len(s.engine.joins) != 1 || len(s.engine.switches) != 1 || s.engine.switches[0].Target.Browser != access.BrowserTailnet {
		t.Fatalf("the first run joined %v and switched %v, want one join and a switch to tailnet", s.engine.joins, s.engine.switches)
	}
	if !strings.Contains(out, "To join this machine to your tailnet, open this link and approve the machine within 10 minutes:\n  https://login.tailscale.com/a/approve-test\n") {
		t.Errorf("the first run printed no approval link:\n%s", out)
	}
	if got := accessOf(t); got != access.BrowserTailnet {
		t.Errorf("the CYFR is reached as %s, want tailnet", got)
	}
	log := s.log()
	join, start := slices.Index(log, "ENGINE join  new_node=false key=false"), slices.Index(log, "ENGINE start up")
	if join < 0 || start < join {
		t.Errorf("the first run's engine calls are\n%s\nwant the join before the start", strings.Join(log, "\n"))
	}
	if !strings.Contains(out, "\nOpen https://cyfr.tail1234.ts.net/setup#"+setupTokenOf(t)+" on your phone or laptop, with Tailscale on, to set up its first person.\n") {
		t.Errorf("the first run does not end on the tailnet setup link:\n%s", out)
	}
}

// A tailnet join that is not made leaves CYFR started on this computer
// only, at its private address with its setup link, and the first run
// ends on why and on the command that joins it, with the exit status
// `cyfr access browser tailnet` gives for the same join.
func TestAJoinNotMadeLeavesTheFirstRunStartedOnThisComputer(t *testing.T) {
	for _, code := range []string{"tailnet_join_expired", "tailnet_join_unapproved", "tailnet_https_off"} {
		t.Run(code, func(t *testing.T) {
			s := newFirstRunScenario(t)
			payload := map[string]string{}
			if code == "tailnet_https_off" {
				payload = httpsOff()
			}
			s.engine.join = func(ctx context.Context, r access.JoinRequest) (access.Receipt, error) {
				r.OnAuthURL("https://login.tailscale.com/a/approve-test")
				return access.Receipt{Op: "join", State: "completed", Outcome: "failed", Code: code, Payload: payload}, nil
			}
			out, err := firstUp(t, true, "1\n")
			want := access.Refuse(code, payload).Message() + "\nCYFR is reached from this computer only. Run `cyfr access browser tailnet` to join this computer to your tailnet."
			if err == nil || err.Error() != want {
				t.Fatalf("cyfr up answered %v, want %q\n%s", err, want, out)
			}
			if got := accessOf(t); got != access.BrowserNone || len(s.engine.switches) != 0 || s.engine.starts != 1 {
				t.Errorf("the CYFR is reached as %s, switched %v, started %d times; want none, no switch, one start", got, s.engine.switches, s.engine.starts)
			}
			if !strings.Contains(out, "CYFR server started.\n  Prism on this computer: "+projectPrivate(t)+"/\n"+firstSetupLine(t, projectPrivate(t))) {
				t.Errorf("the first run did not start CYFR on this computer:\n%s", out)
			}
			accessErr := runAccess(t.Context(), access.BrowserTailnet, accessOptions{}, true, io.Discard)
			if accessErr == nil || ExitStatus(err) != ExitStatus(accessErr) {
				t.Errorf("the first run exits %d, cyfr access browser tailnet %d (%v)", ExitStatus(err), ExitStatus(accessErr), accessErr)
			}
		})
	}
}

// With no terminal, the first run asks nothing (noInput fails a read) and
// starts CYFR on this computer only, with no join and no switch.
func TestTheFirstRunWithNoTerminalAsksNothingAndStartsOnThisComputer(t *testing.T) {
	s := newFirstRunScenario(t)
	out, err := firstUp(t, false, "")
	if err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	if strings.Contains(out, reachQuestion) || accessOf(t) != access.BrowserNone || len(s.engine.joins) != 0 || len(s.engine.switches) != 0 || s.engine.starts != 1 {
		t.Errorf("with no terminal the first run printed\n%s\njoined %v, switched %v, started %d times, reached as %s", out, s.engine.joins, s.engine.switches, s.engine.starts, accessOf(t))
	}
	if !strings.Contains(out, "CYFR server started.\n  Prism on this computer: "+projectPrivate(t)+"/\n"+firstSetupLine(t, projectPrivate(t))) {
		t.Errorf("the first run did not start CYFR on this computer:\n%s", out)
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
// there was none: declined at the question that installs Docker, a
// refused password, an account outside the sudo group, a folder Docker
// cannot name a project after, an interrupt at the screen question.
func TestAFirstRunThatWritesNothingLeavesNoFolder(t *testing.T) {
	for _, c := range []struct {
		name, folder, input string
		set                 func(s *standIn)
		// said is in what the run printed or its error.
		said string
	}{
		{"Docker's install declined", "cyfr", "no\n", func(*standIn) {}, "Nothing was installed. Run cyfr up again when you want to continue."},
		{"a refused password", "cyfr", "yes\n", func(s *standIn) { s.authErr = errors.New("exit status 1") }, "The password was not accepted, so nothing was changed. Run `cyfr up` again to try again"},
		{"an account outside the sudo group", "cyfr", "", func(s *standIn) { s.administrator, s.member = nil, []string{"users"} }, "Nothing was changed. Run `cyfr up` again once they have"},
		{"a folder no project is named after", "__", "", func(s *standIn) { s.reachable, s.supported = true, false }, "Docker names it after the folder"},
		{"an interrupt at the screen question", "cyfr", "", func(s *standIn) { s.reachable = true }, "Interrupted; nothing was written."},
	} {
		t.Run(c.name, func(t *testing.T) {
			useFakeEngine(t)
			s := standInMachine(t)
			c.set(s)
			absent := filepath.Join(t.TempDir(), c.folder)
			t.Setenv(folderVar, absent)
			t.Chdir(t.TempDir())
			t.Cleanup(func() { _ = upCmd.Flags().Set("no-pull", "false") })
			askTerminal = func() bool { return true }
			askInput = strings.NewReader(c.input)
			var out string
			var err error
			if c.name == "an interrupt at the screen question" {
				in, asked := blockAfter(t)
				askInput = in
				err = interruptAt(t, asked, func(ctx context.Context) error {
					var err error
					out, err = runCommand(t, ctx, "up", "--no-pull")
					return err
				})
			} else {
				out, err = runCommand(t, t.Context(), "up", "--no-pull")
			}
			if said := fmt.Sprint(out, err); !strings.Contains(said, c.said) {
				t.Errorf("cyfr up printed\n%s\nand answered %v; want it to say %q", out, err, c.said)
			}
			if _, err := os.Lstat(absent); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("the first run left CYFR's folder %s (%v)", absent, err)
			}
		})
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
	if out, err := firstUp(t, false, ""); err != nil {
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
	if out, err := firstUp(t, false, ""); err != nil {
		t.Fatalf("the first run: %v\n%s", err, out)
	}
	token := setupTokenOf(t)
	base, _ := projectEnv(t).value(secretKeyBaseVar)
	if err := access.EditEnvFile(".env", nil, []string{setupTokenVar}); err != nil {
		t.Fatal(err)
	}
	out, err := firstUp(t, false, "")
	if err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	if again := setupTokenOf(t); again == token || !strings.HasPrefix(out, "Added to .env: "+setupTokenVar+".\n") {
		t.Errorf("cyfr up wrote the setup token %q (was %q) and printed:\n%s", again, token, out)
	}
	if kept, _ := projectEnv(t).value(secretKeyBaseVar); kept != base {
		t.Errorf("cyfr up rewrote %s", secretKeyBaseVar)
	}
	if s.engine.starts != 2 || strings.Contains(out, reachQuestion) {
		t.Errorf("cyfr up started %d times in all, or asked how CYFR is reached:\n%s", s.engine.starts, out)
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
	out, err := firstUp(t, false, "")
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
	out, err := firstUp(t, false, "")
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
	if out, err := firstUp(t, false, ""); err != nil {
		t.Fatalf("cyfr up again: %v\n%s", err, out)
	}
	if again, _ := projectEnv(t).value(setupTokenVar); again != token {
		t.Errorf("cyfr up run again changed the setup token from %q to %q", token, again)
	}
}

// On a machine with no display, the first run's setup link is followed by
// the ssh command that brings the address to another computer, with this
// account and this machine's name.
func TestTheFirstRunEndsWithTheSSHLineOnAMachineWithNoDisplay(t *testing.T) {
	account, err := user.Current()
	if err != nil {
		t.Fatal(err)
	}
	host, err := os.Hostname()
	if err != nil {
		t.Fatal(err)
	}
	newFirstRunScenario(t)
	stubLauncher(t, false, nil)
	out, err := firstUp(t, true, "2\n")
	if err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	want := firstSetupLine(t, projectPrivate(t)) +
		"The first person is set up in a browser, not from this terminal alone.\n" +
		"From another computer: ssh -L 4000:127.0.0.1:4000 " + account.Username + "@" + host + ", then open the link there.\n" +
		"With no other computer: run cyfr access browser tailnet (needs a Tailscale account); your phone opens its link.\n"
	if !strings.Contains(out, want) {
		t.Errorf("with no display the first run printed:\n%s\nwant:\n%s", out, want)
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
// says so and that cyfr up goes on from there, exits as an interruption,
// asks nothing more and starts nothing. Run again, cyfr up keeps the files
// and keys, asks how CYFR is reached, and starts it.
func TestAnInterruptedFirstRunEndsAndCyfrUpGoesOnFromThere(t *testing.T) {
	s := newFirstRunScenario(t)
	s.answer("pull.block", "")
	askTerminal = func() bool { return true }
	askInput = strings.NewReader("2\n")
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
	if first.err == nil || first.err.Error() != "Interrupted. CYFR's setup in "+dir+" is not finished: run 'cyfr up' to finish it." {
		t.Errorf("the interrupted first run ends with %v", first.err)
	}
	if strings.Contains(first.out, reachQuestion) || s.engine.starts != 0 {
		t.Errorf("the interrupted first run asked or started (%d starts):\n%s", s.engine.starts, first.out)
	}
	env, err := os.ReadFile(".env")
	if err != nil {
		t.Fatalf("the interrupted first run kept no .env: %v", err)
	}

	_ = os.Remove(filepath.Join(s.fake, "pull.block"))
	out, err := firstUp(t, true, "2\n")
	if err != nil {
		t.Fatalf("cyfr up after the interrupt: %v\n%s", err, out)
	}
	// The keys are kept; the answer is added.
	if again, _ := os.ReadFile(".env"); !bytes.Equal(again, append(env, "CYFR_BROWSER=none\n"...)) {
		t.Errorf("cyfr up after the interrupt changed .env other than by its answer:\n%s\nwas:\n%s", again, env)
	}
	started := "CYFR server started.\n  Prism on this computer: " + projectPrivate(t) + "/\n" + firstSetupLine(t, projectPrivate(t))
	if !strings.Contains(out, reachQuestion) || !strings.Contains(out, started) || s.engine.starts != 1 {
		t.Errorf("cyfr up after the interrupt printed (%d starts):\n%s\nwant the question, then:\n%s", s.engine.starts, out, started)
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
		if _, err := firstUp(t, false, ""); err != nil {
			t.Fatalf("cyfr up: %v", err)
		}
	}
}

// After the reach question the first run prints one ending, once, every
// line of it true for the answer: on a machine with no display, answered
// this computer only, the private address, the setup link there and the
// ssh lines that bring it to another computer, naming no tailnet address;
// answered Tailscale, the tailnet address and its setup link, opened with
// Tailscale on, and no ssh lines.
func TestTheFirstRunEndsOnceWithWhatIsTrueForItsAnswer(t *testing.T) {
	account, err := user.Current()
	if err != nil {
		t.Fatal(err)
	}
	host, err := os.Hostname()
	if err != nil {
		t.Fatal(err)
	}
	const linkLater = "The link for the CYFR app is not ready yet (the server's answer does not read: 0 lines starting CYFR_LINK_TEXT=, want one); `cyfr access link show` prints it once it is.\n"
	for _, c := range []struct {
		name, answers string
		ending        func() string
	}{
		{"this computer only", "2\n", func() string {
			return "CYFR server started.\n  Prism on this computer: " + projectPrivate(t) + "/\n" +
				firstSetupLine(t, projectPrivate(t)) +
				"The first person is set up in a browser, not from this terminal alone.\n" +
				"From another computer: ssh -L 4000:127.0.0.1:4000 " + account.Username + "@" + host + ", then open the link there.\n" +
				"With no other computer: run cyfr access browser tailnet (needs a Tailscale account); your phone opens its link.\n" +
				linkLater
		}},
		{"Tailscale", "\n", func() string {
			return "CYFR server started.\n  Prism on this computer: " + projectPrivate(t) + "/\n" +
				"  Prism in a browser:     https://cyfr.tail1234.ts.net/\n" +
				"\nOpen https://cyfr.tail1234.ts.net/setup#" + setupTokenOf(t) + " on your phone or laptop, with Tailscale on, to set up its first person.\n" +
				linkLater
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			newFirstRunScenario(t)
			stubLauncher(t, false, nil)
			out, err := firstUp(t, true, c.answers)
			if err != nil {
				t.Fatalf("cyfr up: %v\n%s", err, out)
			}
			after := out[strings.Index(out, reachQuestion):]
			if strings.Contains(after, "Done. CYFR is reached") {
				t.Errorf("the first run closed the change before CYFR started:\n%s", after)
			}
			ending := after[strings.Index(after, "CYFR server started.\n"):]
			if want := c.ending(); ending != want {
				t.Errorf("after the question the first run ended:\n%q\nwant:\n%q", ending, want)
			}
		})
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
			out, err := firstUp(t, false, "")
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

// The reach question is asked until it is answered, and never after: a
// first run answered this computer only, or Tailscale and switched, whose
// start fails, is not asked again by the next cyfr up, which starts CYFR
// as it was answered.
func TestTheReachQuestionIsAskedOnlyUntilItIsAnswered(t *testing.T) {
	for _, c := range []struct {
		name, answers, reached string
	}{
		{"this computer only", "2\n", access.BrowserNone},
		{"Tailscale", "\n", access.BrowserTailnet},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newFirstRunScenario(t)
			s.engine.startErr = errors.New("cyfr did not become healthy")
			out, err := firstUp(t, true, c.answers)
			if err == nil || !strings.Contains(out, reachQuestion) {
				t.Fatalf("the first run asked %v and answered %v, want the question and the start's failure:\n%s", strings.Contains(out, reachQuestion), err, out)
			}
			s.engine.startErr = nil
			joins := len(s.engine.joins)
			out, err = firstUp(t, true, "")
			if err != nil {
				t.Fatalf("cyfr up again: %v\n%s", err, out)
			}
			if strings.Contains(out, reachQuestion) || len(s.engine.joins) != joins {
				t.Errorf("cyfr up asked how CYFR is reached again, or joined again:\n%s", out)
			}
			if got := accessOf(t); got != c.reached || !strings.Contains(out, "CYFR server started.\n") {
				t.Errorf("cyfr up started CYFR reached as %s, want %s:\n%s", got, c.reached, out)
			}
		})
	}
}

// One answer says what CYFR's folder holds: a CYFR set up is its compose
// file and a .env that says how CYFR is reached. A folder with less, as a
// first run interrupted at its download or before the question was
// answered leaves it, is a setup not finished: the install script's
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
				if _, err := firstUp(t, false, ""); err != nil {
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
			out, err := firstUp(t, true, "2\n")
			if err != nil || !strings.Contains(out, reachQuestion) || s.engine.starts != starts+1 || accessOf(t) != access.BrowserNone {
				t.Errorf("cyfr up answered %v, started %d times and left CYFR reached as %q, want the first run asked and started:\n%s", err, s.engine.starts-starts, accessOf(t), out)
			}
		})
	}
}

// A domain or a proxy count the change refuses is asked again at the
// question, with the change's own reason, as a choice that is none of the
// four is; the reason alone, since the question is asked again on the
// next line and there is no command to run again, and it is never printed
// back inside a command to run. At the end of the input it answers this
// computer only, naming no command.
func TestAValueTheChangeRefusesIsAskedAgain(t *testing.T) {
	reason := func(target access.Target) string {
		t.Helper()
		_, err := access.Derive(target, access.Current{Port: 4000}, nil)
		var refused *access.Refusal
		if !errors.As(err, &refused) {
			t.Fatalf("the change took %+v (%v)", target, err)
		}
		asked := access.Refuse("access_invalid_asked", refused.Payload).Message()
		if command := engineFailure(err).Error(); !strings.HasPrefix(command, asked) || !strings.HasSuffix(asked, ".") || strings.Contains(asked, "run the command again") {
			t.Fatalf("the question's reason %q is not the command's refusal %q without its ending", asked, command)
		}
		return asked
	}
	domainReason := reason(access.Target{Browser: access.BrowserDomain, Domain: "not a domain!"})
	hopsReason := reason(access.Target{Browser: access.BrowserProxy, Domain: "cyfr.example.com", Hops: "abc"})
	for _, c := range []struct {
		name, answers, reason, reached string
	}{
		{"a domain", "3\nnot a domain!\ncyfr.example.com\n", domainReason, access.BrowserDomain},
		{"a proxy count", "4\ncyfr.example.com\nabc\n2\n", hopsReason, access.BrowserProxy},
		{"a domain, then the end of the input", "3\nnot a domain!\n", "", access.BrowserNone},
	} {
		t.Run(c.name, func(t *testing.T) {
			newFirstRunScenario(t)
			saved := lookupDomain
			t.Cleanup(func() { lookupDomain = saved })
			lookupDomain = func(context.Context, string) error { return nil }
			out, err := firstUp(t, true, c.answers)
			if err != nil {
				t.Fatalf("cyfr up: %v\n%s", err, out)
			}
			if c.reason != "" && !strings.Contains(out, c.reason+"\n") || strings.Contains(out, "run the command again") {
				t.Errorf("the refused value was not asked again with the reason %q alone:\n%s", c.reason, out)
			}
			if got := accessOf(t); got != c.reached || strings.Contains(out, "--domain not a domain!") || strings.Contains(out, "--proxy-hops abc") {
				t.Errorf("CYFR is reached as %s, want %s, or the refused value was named in a command:\n%s", got, c.reached, out)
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
			{"another CYFR", "Nothing was written in {absent}: this computer already has a CYFR, in /home/ada/walk3, and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to /home/ada/walk3", func(s *updateScenario) {
				s.answer("network-ls-com.docker.compose.network.out", "n0\nn1\nn2\n")
				s.answer("network-inspect.out", network("default", "172.16.230.0/24")+"\n"+network("edge", "172.16.234.0/24")+"\n"+network("locus", "172.16.231.0/24")+"\n")
				s.answer("working-dir.out", "/home/ada/walk3\n")
			}},
			{"Docker not answering", "Docker could not be asked whether this computer holds another CYFR (Cannot connect to the Docker daemon. Is the docker daemon running?), so nothing was written in {absent}", func(s *updateScenario) {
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

// The first run's tailnet join runs its container from the image the join
// names: where this machine lacks it, it is pulled, said as every pull is,
// before the join and its approval link; where it is there, nothing is
// pulled or said; with --no-pull it is not looked at.
func TestTheFirstRunsJoinPullsItsImageBeforeTheApprovalLink(t *testing.T) {
	for _, c := range []struct {
		name           string
		absent, noPull bool
	}{{"absent", true, false}, {"present", false, false}, {"absent, --no-pull", true, true}} {
		t.Run(c.name, func(t *testing.T) {
			s := newFirstRunScenario(t)
			if c.absent {
				s.answer("image.absent", fakeJoinImage+"\n")
			}
			askTerminal, askInput = func() bool { return true }, strings.NewReader("\n")
			args := []string{"up"}
			if c.noPull {
				args = append(args, "--no-pull")
			}
			out, err := runCommand(t, t.Context(), args...)
			if err != nil {
				t.Fatalf("cyfr up: %v\n%s", err, out)
			}
			log := s.log()
			pull := slices.IndexFunc(log, func(l string) bool { return strings.HasPrefix(l, "pull --quiet "+fakeJoinImage) })
			look := slices.IndexFunc(log, func(l string) bool { return strings.HasPrefix(l, "image inspect --format {{.Id}} "+fakeJoinImage) })
			join := slices.Index(log, "ENGINE join  new_node=false key=false")
			said, link := strings.Index(out, "Pulling "+fakeJoinImage+"\n"), strings.Index(out, "To join this machine to your tailnet")
			switch {
			case join < 0 || link < 0:
				t.Fatalf("the first run did not join:\n%s\n%s", strings.Join(log, "\n"), out)
			case c.noPull:
				if look >= 0 || pull >= 0 || said >= 0 {
					t.Errorf("with --no-pull the join's image was looked at or pulled:\n%s\n%s", strings.Join(log, "\n"), out)
				}
			case c.absent:
				if look < 0 || pull < 0 || pull > join || said < 0 || said > link {
					t.Errorf("the absent join image was not pulled and said before the join and its link:\n%s\n%s", strings.Join(log, "\n"), out)
				}
			default:
				if look < 0 || look > join || pull >= 0 || said >= 0 {
					t.Errorf("the join image there was pulled or said, or not looked at before the join:\n%s\n%s", strings.Join(log, "\n"), out)
				}
			}
		})
	}
}

// A first run whose change of how CYFR is reached meets another command
// holding the lock ends on the lock's refusal, said once: nothing was
// changed, nothing is started, and the question is still unanswered, so
// cyfr up asks it again once the lock is free.
func TestAFirstRunThatMeetsTheLockSaysSoOnce(t *testing.T) {
	s := newFirstRunScenario(t)
	if out, err := firstUp(t, false, ""); err != nil {
		t.Fatalf("the first run: %v\n%s", err, out)
	}
	if err := access.EditEnvFile(".env", nil, []string{"CYFR_BROWSER"}); err != nil {
		t.Fatal(err)
	}
	starts := s.engine.starts
	s.engine.holder = "cyfr up on lilaqua"
	saved := lookupDomain
	t.Cleanup(func() { lookupDomain = saved })
	lookupDomain = func(context.Context, string) error { return nil }
	out, err := firstUp(t, true, "3\ncyfr.example.com\n")
	busy := refusalError{(&access.ErrBusy{Holder: "cyfr up on lilaqua"}).Refusal()}.Error()
	if err == nil || err.Error() != busy {
		t.Errorf("the first run answered:\n%v\nwant the lock's refusal alone:\n%s\n%s", err, busy, out)
	}
	if s.engine.starts != starts || accessOf(t) != "" {
		t.Errorf("the first run started %d times and left CYFR reached as %q", s.engine.starts-starts, accessOf(t))
	}
}

// An interrupt during the first run's Tailscale join says what the join
// left first, in its own words, then ends the first run as an interrupt
// does: the machine joined, or the join's cancel that failed.
func TestAnInterruptDuringTheFirstRunsJoinSaysWhatTheJoinLeft(t *testing.T) {
	for _, c := range []struct {
		name   string
		joined bool
		said   string
	}{
		{"joined", true, "the join was interrupted after the machine joined your tailnet as cyfr.tail1234.ts.net"},
		{"its cancel failed", false, "the join was interrupted, and cancelling it failed (the join's container did not answer)"},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newFirstRunScenario(t)
			ctx, interrupt := context.WithCancel(t.Context())
			defer interrupt()
			if !c.joined {
				s.engine.cancelErr = errors.New("the join's container did not answer")
			}
			s.engine.join = func(ctx context.Context, r access.JoinRequest) (access.Receipt, error) {
				interrupt()
				if !c.joined {
					return access.Receipt{}, ctx.Err()
				}
				rec := okReceipt("join")
				rec.RequestID = r.ID
				rec.Payload = map[string]string{"join_id": "join-" + r.ID, "name": "cyfr.tail1234.ts.net", "node_id": "nTESTNODE1CNTRL"}
				return rec, nil
			}
			askTerminal = func() bool { return true }
			askInput = strings.NewReader("\n")
			out, err := runCommand(t, ctx, "up", "--no-pull")
			if got := ExitStatus(err); got != exitInterrupted {
				t.Errorf("the interrupted first run exits %d (%v), want %d", got, err, exitInterrupted)
			}
			dir, _ := os.Getwd()
			ended := "\nInterrupted. CYFR's setup in " + dir + " is not finished: run 'cyfr up' to finish it."
			if err == nil || !strings.HasPrefix(err.Error(), c.said) || !strings.HasSuffix(err.Error(), ended) {
				t.Errorf("the interrupted first run ends with:\n%v\nwant %q first, then %q", err, c.said, ended)
			}
			if s.engine.starts != 0 {
				t.Errorf("the interrupted first run started CYFR:\n%s", out)
			}
		})
	}
}

// What of CYFR's folder and the CLI a person can remove is laid down again
// by cyfr up where CYFR is set up: .gitignore, data/ and aqua/, and the
// CLI's local context at the port .env names, made the current one where
// the current names none.
func TestUpLaysDownWhatAPersonRemovedOfTheFolder(t *testing.T) {
	newFirstRunScenario(t)
	if _, err := firstUp(t, false, ""); err != nil {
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
	if out, err := firstUp(t, false, ""); err != nil {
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

// The first run with the screen chosen ends as a start on a machine whose
// screen has not started yet ends: on the reboot that shows setup there,
// with no setup link.
func TestTheFirstRunWithTheScreenEndsOnTheReboot(t *testing.T) {
	// The stand-in machine's PATH is one folder of its own, then the
	// scenario's docker on it, and after them the few tools that docker's
	// script runs: no sudo or other program of the machine's.
	tools := t.TempDir()
	for _, name := range []string{"cat", "rm", "ls", "wc", "ps", "sleep", "grep", "sed", "tr", "sha256sum", "mkdir", "touch", "head", "tail", "cut", "sort", "mv", "cp"} {
		if path, err := exec.LookPath(name); err == nil {
			if err := os.Symlink(path, filepath.Join(tools, name)); err != nil {
				t.Fatal(err)
			}
		}
	}
	m := standInMachine(t)
	m.reachable = true
	// The service the screen's commands enable is enabled once they ran,
	// and has not started.
	enabled := false
	apply, applyInput := machine.apply, machine.applyInput
	enables := func(commands []string) {
		enabled = enabled || slices.Contains(commands, "systemctl enable cyfr-screen")
	}
	machine.apply = func(commands []string) error { enables(commands); return apply(commands) }
	machine.applyInput = func(commands []string, input []byte) error { enables(commands); return applyInput(commands, input) }
	machine.screenService = func() (bool, bool, error) { return enabled, false, nil }
	s := newFirstRunScenario(t)
	t.Setenv("PATH", os.Getenv("PATH")+string(os.PathListSeparator)+tools)
	stubLauncher(t, false, nil)
	// A development build installs no CYFR app with the screen, which a
	// release downloads.
	saved := version.Version
	t.Cleanup(func() { version.Version = saved })
	version.Version = "dev"
	out, err := firstUp(t, true, "1\n2\n")
	if err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	if installed := len(m.applied) == 1 && slices.Contains(m.applied[0], "systemctl enable cyfr-screen"); !installed || s.engine.starts != 1 {
		t.Fatalf("applied %q and started %d times, want the screen installed and one start:\n%s", m.applied, s.engine.starts, out)
	}
	ending := "CYFR server started.\n  Prism on this computer: " + projectPrivate(t) + "/\n\nNow run sudo reboot. This screen opens setup at power-on.\n"
	if !strings.Contains(out, ending) || strings.Contains(out, "/setup#") {
		t.Errorf("the first run printed:\n%s\nwant it to end on:\n%s", out, ending)
	}
}
